#!/usr/bin/env bash
# Chapter 19.06: etcd and control-plane state: keyspace, backup, restore and
# rebuild. Tier A (kind).
#
# The script makes and deletes three one-node kind clusters of its own, one at
# a time: p19-06-etcd (the source), p19-06-etcd again (the rebuild, which needs
# the old node's name) and p19-06-other (a rebuild under another name, on
# purpose). It runs only against those clusters: every kubectl step checks that
# the context starts with kind-, and nothing here reaches a cloud. Lab clusters
# are disposable and the lab host's disk is slow, so the kubeadm patch sets
# etcd's unsafe-no-fsync: do not copy that flag to a cluster you care about. The
# clusters keep the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml.
#
# What it shows, in order: the /registry keyspace grouped by resource, an
# object's revisions and a compaction, the apiserver's storage metrics against
# what etcd holds, one Secret read raw from etcd with and without encryption at
# rest, a snapshot and a restore that loses a ConfigMap made after it, the
# recovery kit, a systemd timer on the node that takes an age-encrypted
# snapshot and uploads it to a Garage object store (a container on the kind
# network) with retention and a restore test, a timed rebuild from the kit and
# the bucket on a new cluster whose node has a different address, and a rebuild
# under another node name to show what that costs.
#
# It creates: three kind clusters (one at a time), one Garage container
# (p19-06-garage), one busybox container (p19-06-hold), a namespace p19-06-app
# labelled restricted, and temporary directories. It deletes all of them on
# exit. Tools are downloaded at pinned releases and checked against the
# published SHA-256: etcd v3.7.0 (etcdctl, etcdutl), age v1.4.0 and rclone
# v1.76.1. Garage v2.6.0 and busybox are pinned by digest.
set +e

# RTO target for this lab-sized cluster, stated before the run (seconds).
RTO_TARGET=600
CLUSTER=p19-06-etcd
NODE=$CLUSTER-control-plane
NS=p19-06-app
GARAGE=p19-06-garage
HOLD=p19-06-hold
BUCKET=etcd-backups
# The Kubernetes 1.37.0 node image kind v0.33.0 publishes, pinned by digest.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# busybox:1.36, pinned by digest (the image 05.02 uses).
BB=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
# dxflrs/garage:v2.6.0 (index digest).
GARAGE_IMAGE=dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
ETCD_VER=v3.7.0
ETCD_SHA=b05cb07f5686dab8f9cdab89986b44f0dd24aaf5c627176aff325e21fa56f9f0
AGE_VER=v1.4.0
AGE_SHA=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
RCLONE_VER=v1.76.1
RCLONE_SHA=76e009a1d5d9325eeec3f9e0f6140c48f7b06a8cc66cec4d8ce8f1024ffa6c31

# Read commands from stdin. A command ends at the first line where the text so
# far is complete shell (a trailing backslash continues it). Each command is
# printed as "$ command", run in this shell, and followed by its output, with
# IPv4 addresses masked (127.0.0.1 and 0.0.0.0 stay). $NODE prints as the
# node's name.
run() {
  local line acc="" out="$work/.out"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$acc" ] && [ -z "$line" ] && continue
    acc=${acc:+$acc$'\n'}$line
    case $line in *\\) continue ;; esac
    bash -n <<<"$acc" 2>/dev/null || continue
    printf '$ %s\n' "${acc//\$NODE/$NODE}"
    eval "$acc" </dev/null >"$out" 2>&1
    sed -E 's/\b(127\.0\.0\.1|0\.0\.0\.0)\b/@@\1/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<ip>/g; s/@@//g' "$out"
    acc=""
  done
  echo
}
# wait_for 'command' N: poll the command every 5 seconds, N times.
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep 5; done; return 1; }
# Helpers the commands below call. ectl runs etcdctl in the node with the
# node's own client certificate; s3 runs rclone in the node against Garage.
ectl() {
  docker exec "$NODE" etcdctl --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key "$@"
}
s3() { docker exec --env-file "$KIT/backup.env" "$NODE" rclone "$@"; }
api_ready() { kubectl get --raw /readyz >/dev/null 2>&1; }
context_check() {
  local ctx; ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-"$CLUSTER") echo "kubectl context: $ctx"; echo ;;
    *) echo "refusing to run: kubectl context '$ctx' is not the kind-$CLUSTER cluster" >&2; exit 2 ;; esac
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
# Refuse before anything is made and before the cleanup trap exists, so a
# refusal never deletes what it found.
if kind get clusters 2>/dev/null | grep -qx -e "$CLUSTER" -e p19-06-other \
  || docker ps -a --format '{{.Names}}' | grep -qx -e "$GARAGE" -e "$HOLD"; then
  echo "refusing to run: $CLUSTER, p19-06-other, $GARAGE or $HOLD already exists" >&2; exit 2
fi
work=$(mktemp -d) && cd "$work" || exit 1
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
ENC_DIR=$work/enc KIT=$work/kit BIN=$work/bin
mkdir -p "$ENC_DIR" "$KIT/pki/etcd" "$KIT/enc" "$BIN"
export KUBECONFIG=$work/kubeconfig
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  kind delete cluster --name p19-06-other >/dev/null 2>&1
  docker rm -f "$GARAGE" "$HOLD" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# write_config [with-key]: the EncryptionConfiguration the apiserver reloads.
# Without the key it holds identity only: the flag is on, nothing is encrypted.
write_config() {
  {
    printf '%s\n' 'apiVersion: apiserver.config.k8s.io/v1' 'kind: EncryptionConfiguration' \
      'resources:' '  - resources: ["secrets"]' '    providers:'
    [ "${1:-}" = with-key ] && printf '      - secretbox:\n          keys:\n            - name: key1\n              secret: %s\n' "$(cat "${KEYFILE:-$work/key1}")"
    printf '      - identity: {}\n'
  } >"${ENC_MOUNT:-$ENC_DIR}/encryption-config.yaml.new" && chmod 0600 "${ENC_MOUNT:-$ENC_DIR}/encryption-config.yaml.new" \
    && mv "${ENC_MOUNT:-$ENC_DIR}/encryption-config.yaml.new" "${ENC_MOUNT:-$ENC_DIR}/encryption-config.yaml"
}
enc_metrics() { kubectl get --raw /metrics | grep '^apiserver_encryption_config_controller' | sort; }
# apply_config [with-key]: write the file and wait until the apiserver reloads it.
apply_config() {
  local before i; before=$(enc_metrics); write_config "$@"
  for i in $(seq 1 60); do
    [ "$(enc_metrics)" != "$before" ] && { echo "apiserver reloaded the encryption config"; return 0; }
    sleep 5
  done
  echo "the apiserver did not reload the config within 5 minutes" >&2; return 1
}

# kind_config [rebuild]: the cluster config. With "rebuild" it also mounts the
# kit's CA and service account key files, so kubeadm reuses them.
kind_config() {
  {
    cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
      - hostPath: ${ENC_MOUNT:-$ENC_DIR}
        containerPath: /etc/kubernetes/enc
        readOnly: true
YAML
    if [ "${1:-}" = rebuild ]; then
      for f in ca.crt ca.key sa.key sa.pub front-proxy-ca.crt front-proxy-ca.key etcd/ca.crt etcd/ca.key; do
        printf '      - hostPath: %s/pki/%s\n        containerPath: /etc/kubernetes/pki/%s\n        readOnly: true\n' "$KIT" "$f" "$f"
      done
    fi
    cat <<'YAML'
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        timeouts:
          controlPlaneComponentHealthCheck: 15m0s
          kubeletHealthCheck: 15m0s
          kubernetesAPICall: 5m0s
          tlsBootstrap: 15m0s
          discovery: 15m0s
      - |
        kind: ClusterConfiguration
        apiVersion: kubeadm.k8s.io/v1beta4
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
            - name: encryption-provider-config
              value: /etc/kubernetes/enc/encryption-config.yaml
            - name: encryption-provider-config-automatic-reload
              value: "true"
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
            - name: encryption
              hostPath: /etc/kubernetes/enc
              mountPath: /etc/kubernetes/enc
              readOnly: true
              pathType: DirectoryOrCreate
YAML
  } >kind.yaml
}

# push_tools: put etcdctl, etcdutl and rclone into the node (age comes in step 10b).
push_tools() { for t in etcdctl etcdutl rclone; do docker cp "$BIN/$t" "$NODE:/usr/local/bin/$t"; done; }

# restore_etcd FILE-IN-NODE: the restore, the same on both clusters.
restore_etcd() {
  SNAP=$1
  run <<'CMD'
docker exec "$NODE" mkdir -p /etc/kubernetes/manifests-off
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests-off/'
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^(etcd|kube-apiserver)$" | wc -l)" = 0 ]' 24
docker exec "$NODE" crictl ps -q --name '^(etcd|kube-apiserver)$' | wc -l
CMD
  run <<'CMD'
NAME=$(docker exec "$NODE" sed -n 's/^ *- --name=//p' /etc/kubernetes/manifests-off/etcd.yaml)
PEER=$(docker exec "$NODE" sed -n 's/^ *- --initial-advertise-peer-urls=//p' /etc/kubernetes/manifests-off/etcd.yaml)
docker exec "$NODE" etcdutl snapshot restore "$SNAP" --name "$NAME" --initial-cluster "$NAME=$PEER" --initial-advertise-peer-urls "$PEER" --data-dir /var/lib/etcd-restored --bump-revision 1000000000 --mark-compacted >/dev/null 2>&1 && echo "snapshot restored into /var/lib/etcd-restored" || echo "restore failed"
docker exec "$NODE" ls /var/lib/etcd-restored/member
CMD
  run <<'CMD'
docker exec "$NODE" sed -i 's#^\( *path: \)/var/lib/etcd$#\1/var/lib/etcd-restored#' /etc/kubernetes/manifests-off/etcd.yaml
docker exec "$NODE" grep -B2 -A1 'name: etcd-data' /etc/kubernetes/manifests-off/etcd.yaml
docker exec "$NODE" sh -c 'mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/'
wait_for api_ready 60 && echo "apiserver ready again"
docker exec "$NODE" rmdir /etc/kubernetes/manifests-off
CMD
}

echo '## step 1: pinned tools, checked against the published SHA-256'
cat >fetch.sh <<'SH'
set -e
dl() { curl -fsSL --retry 3 -o "$2" "$1"; }
dl https://github.com/etcd-io/etcd/releases/download/$ETCD_VER/etcd-$ETCD_VER-linux-amd64.tar.gz etcd.tgz
dl https://github.com/etcd-io/etcd/releases/download/$ETCD_VER/SHA256SUMS SHA256SUMS
grep " etcd-$ETCD_VER-linux-amd64.tar.gz\$" SHA256SUMS | grep -q "^$ETCD_SHA" && echo "etcd $ETCD_VER: the pin matches the release's SHA256SUMS"
echo "$ETCD_SHA  etcd.tgz" | sha256sum -c -
dl https://github.com/FiloSottile/age/releases/download/$AGE_VER/age-$AGE_VER-linux-amd64.tar.gz age.tgz
echo "$AGE_SHA  age.tgz" | sha256sum -c -
dl https://github.com/rclone/rclone/releases/download/$RCLONE_VER/rclone-$RCLONE_VER-linux-amd64.zip rclone.zip
dl https://github.com/rclone/rclone/releases/download/$RCLONE_VER/SHA256SUMS RSUMS
grep " rclone-$RCLONE_VER-linux-amd64.zip\$" RSUMS | grep -q "^$RCLONE_SHA" && echo "rclone $RCLONE_VER: the pin matches the release's SHA256SUMS"
echo "$RCLONE_SHA  rclone.zip" | sha256sum -c -
tar -xzf etcd.tgz --strip-components=1 -C "$BIN" etcd-$ETCD_VER-linux-amd64/etcdctl etcd-$ETCD_VER-linux-amd64/etcdutl
tar -xzf age.tgz --strip-components=1 -C "$BIN" age/age age/age-keygen
unzip -q -j rclone.zip '*/rclone' -d "$BIN"
touch fetched.ok
SH
export ETCD_VER ETCD_SHA AGE_VER AGE_SHA RCLONE_VER RCLONE_SHA BIN
run <<'CMD'
bash fetch.sh
"$BIN/etcdctl" version | head -1; "$BIN/etcdutl" version | head -1; "$BIN/age" --version; "$BIN/rclone" version | head -1
CMD
# fetch.sh stops at the first failed check, but this script (set +e) would go on
# with whatever is in "$BIN": stop here unless every download passed.
[ -f fetched.ok ] || { echo 'refusing to continue: a pinned download failed its checksum' >&2; exit 2; }

echo '## step 2: a one-node kind cluster whose apiserver loads an encryption config'
head -c 32 /dev/urandom | base64 | tr -d '\n' >key1
write_config
kind_config
run <<'CMD'
kind version
kind create cluster --name p19-06-etcd --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
context_check
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
push_tools
run <<'CMD'
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion
kubectl -n kube-system get pod -l component=etcd -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
ectl endpoint status -w json | jq -r '"etcd server " + .[0].Status.version'
ectl endpoint health
CMD

echo '## step 3: the workload, a Secret before encryption, and the keyspace'
cat >app.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: settings, namespace: $NS}
data: {tier: bronze}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 2
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $BB
          command: ["sleep", "3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
run <<'CMD'
kubectl apply -f app.yaml
for i in $(seq 1 60); do kubectl get serviceaccount web -n p19-06-app >/dev/null 2>&1 && break; sleep 1; done
kubectl create secret generic db-credentials -n p19-06-app --from-literal=password=lab-marker-19-06
kubectl -n p19-06-app rollout status deploy/web --timeout=240s
CMD
run <<'CMD'
ectl get /registry --prefix --keys-only | grep -v '^$' | wc -l
ectl get /registry --prefix --keys-only | grep -v '^$' | sed 's#^/registry/##' | awk -F/ '{k=($1 ~ /\./)?$1"/"$2:$1; n[k]++} END {for (k in n) print n[k], k}' | sort -rn | head -n 12
ectl get /registry/configmaps/p19-06-app --prefix --keys-only | grep -v '^$'
ectl get /registry --prefix --keys-only | grep -c "$NODE"
CMD

echo '## step 4: revisions, resourceVersion, and a compaction'
run <<'CMD'
KEY=/registry/configmaps/p19-06-app/settings
ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
kubectl patch cm settings -n p19-06-app --type merge -p '{"data":{"tier":"silver"}}'
ectl get $KEY -w json | jq -c '{header_revision: .header.revision, create_revision: .kvs[0].create_revision, mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
kubectl get cm settings -n p19-06-app -o jsonpath='resourceVersion={.metadata.resourceVersion}{"\n"}'
CMD
OLD_REV=$(ectl get /registry/configmaps/p19-06-app/settings -w json | jq '.kvs[0].mod_revision')
kubectl patch cm settings -n p19-06-app --type merge -p '{"data":{"tier":"gold"}}' >/dev/null
CUR_REV=$(ectl endpoint status -w json | jq '.[0].Status.header.revision')
echo '## step 4b: deliberate failure: read a revision after compaction removed it'
run <<CMD
ectl get /registry/configmaps/p19-06-app/settings --rev=$OLD_REV -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
ectl compact $CUR_REV
ectl get /registry/configmaps/p19-06-app/settings --rev=$OLD_REV 2>&1 | grep '^Error'
ectl get /registry/configmaps/p19-06-app/settings -w json | jq -c '{mod_revision: .kvs[0].mod_revision, version: .kvs[0].version}'
CMD

echo '## step 5: a Secret read raw from etcd, with and without encryption at rest'
run <<'CMD'
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only > before.raw
head -c 4 before.raw | od -An -c
grep -a -o 'lab-marker-19-06' before.raw
CMD
run <<'CMD'
apply_config with-key
kubectl create secret generic api-token -n p19-06-app --from-literal=token=lab-marker-19-06
ectl get /registry/secrets/p19-06-app/api-token --print-value-only > after.raw
grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:' after.raw
grep -a -c 'lab-marker-19-06' after.raw
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -c 'lab-marker-19-06'
CMD
echo '## step 5b: rewrite every Secret so the snapshot holds only ciphertext'
run <<'CMD'
kubectl get secrets --all-namespaces -o json | kubectl replace -f - | grep -c replaced
ectl get /registry/secrets/p19-06-app/db-credentials --print-value-only | grep -a -o 'k8s:enc:[a-z]*:v1:[a-z0-9]*:'
kubectl get secret db-credentials -n p19-06-app -o jsonpath='{.data.password}' | base64 -d; echo
CMD

echo '## step 6: the apiserver storage metrics against what etcd holds'
etcd_count() { ectl get "/registry/$1/" --prefix --count-only -w fields | sed -n 's/^"Count" : //p'; }
api_count() { kubectl get --raw /metrics | sed -n "s/^apiserver_resource_objects{group=\"$2\",resource=\"$1\"} //p"; }
counts_agree() { local r; for r in configmaps secrets serviceaccounts; do [ "$(etcd_count $r)" = "$(api_count $r '')" ] || return 1; done; }
compare_counts() { local r; for r in configmaps secrets serviceaccounts; do echo "$r: etcd keys $(etcd_count $r), apiserver_resource_objects $(api_count $r '')"; done; }
wait_for counts_agree 36
run <<'CMD'
compare_counts
kubectl get --raw /metrics | grep -c '^apiserver_storage_objects'
kubectl get --raw /metrics | grep '^apiserver_storage_size_bytes' | sed 's/storage_cluster_id="[^"]*"/storage_cluster_id="<id>"/'
kubectl get --raw /metrics | grep '^apiserver_resource_size_estimate_bytes' | sort -t' ' -k2 -g -r | head -n 3
ectl endpoint status -w json | jq -c '.[0].Status | {version, dbSize, dbSizeInUse, revision: .header.revision}'
CMD

echo '## step 7: a snapshot'
run <<'CMD'
docker exec "$NODE" mkdir -p /var/backups/etcd
ectl snapshot save /var/backups/etcd/snap-1.db 2>&1 | tail -n 2
docker exec "$NODE" etcdutl snapshot status /var/backups/etcd/snap-1.db -w table
CMD
docker cp "$NODE:/var/backups/etcd/snap-1.db" "$work/snap-1.db"
SNAP_KEYS=$(docker exec "$NODE" etcdutl snapshot status /var/backups/etcd/snap-1.db -w json | jq '.totalKey')

echo '## step 8: change state after the snapshot, then restore the snapshot'
run <<'CMD'
kubectl create configmap after-snapshot -n p19-06-app --from-literal=made=after-the-snapshot
kubectl scale deploy/web -n p19-06-app --replicas=3
kubectl -n p19-06-app rollout status deploy/web --timeout=240s
kubectl get cm,deploy -n p19-06-app
docker exec "$NODE" crictl pods --namespace p19-06-app -q | wc -l
kubectl -n kube-system get pods -l 'component in (kube-controller-manager,kube-scheduler)' -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
CMD
restore_etcd /var/backups/etcd/snap-1.db
run <<'CMD'
kubectl get cm,deploy -n p19-06-app
kubectl get cm after-snapshot -n p19-06-app
ectl endpoint status -w json | jq '.[0].Status.header.revision > 1000000000'
CMD
echo '## step 8b: how the controllers and the kubelet react'
wait_for '[ "$(docker exec "$NODE" crictl pods --namespace p19-06-app -q | wc -l)" = 1 ]' 36
run <<'CMD'
docker exec "$NODE" crictl pods --namespace p19-06-app -q | wc -l
kubectl -n p19-06-app get pods
kubectl -n kube-system get pods -l 'component in (kube-controller-manager,kube-scheduler)' -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep dataDir
CMD
echo '## step 8c: tell kubeadm where the data now lives'
run <<'CMD'
kubectl -n kube-system get cm kubeadm-config -o yaml | sed 's#dataDir: /var/lib/etcd$#dataDir: /var/lib/etcd-restored#' | kubectl replace -f -
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep dataDir
kubectl create configmap before-backup -n p19-06-app --from-literal=made=after-the-restore
CMD

echo '## step 9: the recovery kit: what a rebuild needs besides the snapshot'
GKEY=GK$(openssl rand -hex 16); GSECRET=$(openssl rand -hex 32)
"$BIN/age-keygen" -o "$KIT/age.key" 2>age.pub; RECIPIENT=$(sed -n 's/^Public key: //p' age.pub)
cat >"$KIT/backup.env" <<ENV
AGE_RECIPIENT=$RECIPIENT
BUCKET=$BUCKET
KEEP=3
RCLONE_CONFIG_GARAGE_TYPE=s3
RCLONE_CONFIG_GARAGE_PROVIDER=Other
RCLONE_CONFIG_GARAGE_ENDPOINT=http://$GARAGE:3900
RCLONE_CONFIG_GARAGE_REGION=garage
RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID=$GKEY
RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY=$GSECRET
RCLONE_S3_NO_CHECK_BUCKET=true
RCLONE_CONFIG_GARAGE_FORCE_PATH_STYLE=true
RCLONE_LOG_LEVEL=ERROR
RCLONE_RETRIES=2
RCLONE_LOW_LEVEL_RETRIES=2
RCLONE_CONTIMEOUT=5s
RCLONE_TIMEOUT=30s
ENV
run <<'CMD'
for f in ca.crt ca.key sa.key sa.pub front-proxy-ca.crt front-proxy-ca.key etcd/ca.crt etcd/ca.key; do docker cp "$NODE:/etc/kubernetes/pki/$f" "$KIT/pki/$f"; done
docker cp "$NODE:/etc/kubernetes/admin.conf" "$KIT/admin.conf"
cp "$ENC_DIR/encryption-config.yaml" "$KIT/enc/encryption-config.yaml"
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > "$KIT/kubeadm-ClusterConfiguration.yaml"
cp kind.yaml "$KIT/kind-config.yaml"
chmod -R go-rwx "$KIT"
(cd "$KIT" && find . -type f | sort | xargs stat -c '%a %n')
docker exec "$NODE" ls /etc/kubernetes/pki /etc/kubernetes/pki/etcd
docker exec "$NODE" ls /etc/kubernetes
CMD
CA_FP=$(openssl x509 -in "$KIT/pki/ca.crt" -noout -fingerprint -sha256)
fp() { docker exec "$NODE" cat "$1" | openssl x509 -noout -fingerprint -sha256; }
APISERVER_FP=$(fp /etc/kubernetes/pki/apiserver.crt)
OLD_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$NODE")

echo '## step 10: an object store outside the cluster, on the kind network'
cat >garage.toml <<TOML
metadata_dir = "/tmp/meta"
data_dir = "/tmp/data"
db_engine = "sqlite"
replication_factor = 1
rpc_bind_addr = "0.0.0.0:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$(openssl rand -hex 32)"
[s3_api]
s3_region = "garage"
api_bind_addr = "0.0.0.0:3900"
TOML
chmod 0644 garage.toml
export GARAGE_DEFAULT_ACCESS_KEY=$GKEY GARAGE_DEFAULT_SECRET_KEY=$GSECRET GARAGE_DEFAULT_BUCKET=$BUCKET
run <<'CMD'
docker pull -q dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013
docker pull -q busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
docker run -d --name p19-06-garage --network kind --user 65532:65532 --read-only \
  --tmpfs /tmp:rw,size=256m,uid=65532,gid=65532 --cap-drop ALL --security-opt no-new-privileges \
  --memory 256m --pids-limit 128 -v "$PWD/garage.toml:/etc/garage.toml:ro" \
  -e GARAGE_DEFAULT_ACCESS_KEY -e GARAGE_DEFAULT_SECRET_KEY -e GARAGE_DEFAULT_BUCKET \
  dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013 \
  /garage server --single-node --default-bucket >/dev/null && echo started
wait_for 's3 lsf garage:etcd-backups/' 24 && echo "the node reaches the store by name"
s3 lsf garage:etcd-backups/ | wc -l
CMD
docker ps --format '{{.Names}}' | grep -qx "$GARAGE" || { echo "the object store did not start" >&2; exit 1; }

echo '## step 10b: a systemd timer on the node: encrypted snapshot, upload, retention'
cat >etcd-backup.sh <<'SH'
#!/bin/sh
# Take a snapshot, check it, encrypt it to the public key, upload it, keep the newest $KEEP.
set -eu
NAME=etcd-$(date -u +%Y%m%dT%H%M%SZ).db
SNAP=/var/backups/etcd/$NAME
trap 'rm -f "$SNAP" "$SNAP.age"' EXIT
etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key snapshot save "$SNAP" >/dev/null
etcdutl snapshot status "$SNAP" >/dev/null
age -r "$AGE_RECIPIENT" -o "$SNAP.age" "$SNAP"
rm -f "$SNAP"
rclone copyto "$SNAP.age" "garage:$BUCKET/etcd/$NAME.age"
rm -f "$SNAP.age"
rclone lsf "garage:$BUCKET/etcd/" | sort | head -n -"$KEEP" | while read -r old; do rclone deletefile "garage:$BUCKET/etcd/$old"; done
echo "etcd-backup: uploaded $NAME.age"
SH
cat >etcd-backup.service <<'UNIT'
[Unit]
Description=Encrypted etcd snapshot to the object store
[Service]
Type=oneshot
EnvironmentFile=/etc/etcd-backup/env
ExecStart=/usr/local/sbin/etcd-backup.sh
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=/var/backups/etcd
UNIT
cat >etcd-backup.timer <<'UNIT'
[Unit]
Description=Run the etcd backup
[Timer]
# The chapter uses OnCalendar=hourly with Persistent=true. The lab runs every 15 seconds.
OnActiveSec=5s
OnUnitInactiveSec=15s
AccuracySec=1s
[Install]
WantedBy=timers.target
UNIT
docker cp "$BIN/age" "$NODE:/usr/local/bin/age"
docker exec "$NODE" mkdir -p /etc/etcd-backup
docker cp "$KIT/backup.env" "$NODE:/etc/etcd-backup/env"
docker cp etcd-backup.sh "$NODE:/usr/local/sbin/etcd-backup.sh"
docker cp etcd-backup.service "$NODE:/etc/systemd/system/etcd-backup.service"
docker cp etcd-backup.timer "$NODE:/etc/systemd/system/etcd-backup.timer"
docker exec "$NODE" sh -c 'chmod 0600 /etc/etcd-backup/env && chmod 0755 /usr/local/sbin/etcd-backup.sh && chown root:root /etc/etcd-backup/env'
run <<'CMD'
docker exec "$NODE" systemctl daemon-reload
docker exec "$NODE" systemctl enable --now etcd-backup.timer 2>&1 | tail -n 1
wait_for '[ "$(docker exec "$NODE" journalctl -u etcd-backup.service --no-pager | grep -c "etcd-backup: uploaded")" -ge 4 ]' 60
docker exec "$NODE" systemctl disable --now etcd-backup.timer 2>&1 | tail -n 1
docker exec "$NODE" journalctl -u etcd-backup.service --no-pager -o cat | grep -E 'uploaded|Failed|error' | sed 's/uploaded etcd-[0-9TZ]*/uploaded etcd-<time>/'
docker exec "$NODE" stat -c '%a %U %n' /etc/etcd-backup/env
CMD
run <<'CMD'
s3 lsf garage:etcd-backups/etcd/ | sed 's/etcd-[0-9]*T[0-9]*Z/etcd-<time>/' | sort | uniq -c
s3 lsf garage:etcd-backups/etcd/ | wc -l
s3 cat garage:etcd-backups/etcd/$(s3 lsf garage:etcd-backups/etcd/ | sort | tail -n 1) | head -n 1
CMD

echo '## step 10c: the restore test: decrypt with the private key, which never touched the node'
LATEST=$(s3 lsf "garage:$BUCKET/etcd/" | sort | tail -n 1)
run <<'CMD'
s3 cat "garage:etcd-backups/etcd/$LATEST" | "$BIN/age" -d -i "$KIT/age.key" > restore-test.db
"$BIN/etcdutl" snapshot status restore-test.db -w table
"$BIN/etcdutl" snapshot restore restore-test.db --data-dir "$work/restore-test" >/dev/null 2>&1 && echo "restored into a scratch directory"
grep -a -c 'lab-marker-19-06' restore-test.db
grep -a -c 'k8s:enc:secretbox:v1:key1' restore-test.db
CMD
echo '## step 10d: footprint of the source cluster and the store'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" p19-06-garage
cat /proc/pressure/memory
CMD

echo "## step 11: the timed rebuild. Target: $RTO_TARGET seconds. The kit and the bucket are all it has"
T0=$SECONDS
lap() { printf 'lap %-34s %4ss\n' "$1" $((SECONDS - T0)); }
run <<'CMD'
kind delete cluster --name p19-06-etcd 2>&1 | head -n 1
docker run -d --name p19-06-hold --network kind --user 65534:65534 --read-only --cap-drop ALL --security-opt no-new-privileges --memory 16m busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 sleep 900 >/dev/null && echo "placeholder container started"
CMD
lap "old cluster deleted"
ENC_MOUNT=$KIT/enc
kind_config rebuild
run <<'CMD'
kind create cluster --name p19-06-etcd --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
context_check
lap "new empty cluster is up"
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
push_tools
NEW_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$NODE")
run <<'CMD'
kubectl get ns p19-06-app 2>&1 | tail -n 1
echo "same CA as the kit: $([ "$(fp /etc/kubernetes/pki/ca.crt)" = "$CA_FP" ] && echo yes || echo no)"
echo "same apiserver certificate as before: $([ "$(fp /etc/kubernetes/pki/apiserver.crt)" = "$APISERVER_FP" ] && echo yes || echo no)"
echo "same node address as before: $([ "$OLD_IP" = "$NEW_IP" ] && echo yes || echo no)"
CMD
lap "new cluster checked"
run <<'CMD'
s3 cat "garage:etcd-backups/etcd/$LATEST" | "$BIN/age" -d -i "$KIT/age.key" > rebuild.db
docker exec "$NODE" mkdir -p /var/backups/etcd
docker cp rebuild.db "$NODE:/var/backups/etcd/rebuild.db"
CMD
lap "snapshot fetched and decrypted"
restore_etcd /var/backups/etcd/rebuild.db
lap "etcd restored, apiserver ready"
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^app$" | wc -l)" = 1 ]' 60
wait_for 'kubectl -n p19-06-app rollout status deploy/web --timeout=5s' 60
lap "workload running in the new runtime"
run <<'CMD'
kubectl get nodes
kubectl get cm,deploy,pods -n p19-06-app
kubectl get secret db-credentials -n p19-06-app -o jsonpath='{.data.password}' | base64 -d; echo
docker cp "$KIT/admin.conf" "$NODE:/root/kit-admin.conf"
docker exec "$NODE" kubectl --kubeconfig /root/kit-admin.conf get nodes
CMD
lap "verified"
RTO=$((SECONDS - T0))
if [ "$RTO" -le "$RTO_TARGET" ]; then echo "RTO measured: ${RTO}s against a target of ${RTO_TARGET}s: met"; else echo "RTO measured: ${RTO}s against a target of ${RTO_TARGET}s: MISSED"; fi
echo

echo '## step 12: footprint of the rebuilt cluster and the store'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE" p19-06-garage
cat /proc/pressure/memory
CMD

echo '## step 13: deliberate failure: the same data with a different encryption key'
head -c 32 /dev/urandom | base64 | tr -d '\n' >wrongkey
cp "$KIT/enc/encryption-config.yaml" good-config.yaml
run <<'CMD'
KEYFILE=wrongkey apply_config with-key
kubectl get secret db-credentials -n p19-06-app 2>&1 | cut -c1-400
cp good-config.yaml "$ENC_MOUNT/encryption-config.yaml"
wait_for 'kubectl get secret db-credentials -n p19-06-app' 36 && echo "readable again with the kit's key"
CMD

echo '## step 14: deliberate failure: the same rebuild under another node name'
run <<'CMD'
kind delete cluster --name p19-06-etcd 2>&1 | head -n 1
CMD
CLUSTER=p19-06-other NODE=p19-06-other-control-plane
kind_config rebuild
run <<'CMD'
kind create cluster --name p19-06-other --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 600s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
CMD
context_check
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
push_tools
docker exec "$NODE" mkdir -p /var/backups/etcd
docker cp rebuild.db "$NODE:/var/backups/etcd/rebuild.db"
restore_etcd /var/backups/etcd/rebuild.db
wait_for 'kubectl get node p19-06-etcd-control-plane --no-headers | grep -q NotReady' 48
run <<'CMD'
kubectl get nodes
kubectl -n p19-06-app get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
docker exec "$NODE" crictl ps -q --name '^app$' | wc -l
docker exec "$NODE" journalctl -u kubelet --no-pager -o cat | grep -m 1 -E 'other-control-plane.{1,4} not found' | cut -c1-200
CMD
echo '## step 14b: the way out: delete the old Node and restart the kubelet so it registers'
run <<'CMD'
kubectl delete node p19-06-etcd-control-plane
docker exec "$NODE" systemctl restart kubelet
wait_for 'kubectl get node p19-06-other-control-plane' 36
wait_for '[ "$(docker exec "$NODE" crictl ps -q --name "^app$" | wc -l)" = 1 ]' 48
docker exec "$NODE" crictl ps -q --name '^app$' | wc -l
kubectl -n p19-06-app get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName
kubectl get nodes
CMD
echo '## step 15: cleanup runs on exit: the cluster, the store and the temporary directory'
