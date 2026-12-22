#!/usr/bin/env bash
# Appendix G gauntlet, recording pack core-a: the control plane and the node.
# Tier A (kind).
#
# What it shows. It sets up the core pack with scenarios 1 to 7 and runs the whole
# loop on each: inject, the symptom, a check that must say "not fixed", the fix as
# a reader types it, a check that must say "fixed", and a reset that must end in
# "known-good: ok". The scenarios are 1 a misspelt flag in the API server's static
# Pod manifest, 2 the scheduler's manifest moved out, 3 etcd out of space (the
# NOSPACE alarm), 4 the kubelet of the worker stopped, 5 a stray CNI file on the
# worker, 6 an image for the other CPU architecture, and 7 an expired client
# certificate. The fixes in this file are the answers an appendix would print;
# g-gauntlet.sh, lib.sh, base.sh and g-gauntlet/core-a.sh contain no fix. Scenario
# 7 comes last. Its certificate is signed with the cluster CA key, read from the
# control-plane node for a moment and never printed, with dates in the past.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and checks
# that the only kubectl context is kind-pg-gauntlet. Namespaces g-base, g-s02,
# g-s03, g-s05, g-s06 and g-s07, restricted, each with a ServiceAccount that
# mounts no token and a default-deny NetworkPolicy with allows for DNS and the
# namespace (g-base has no policy: it holds only the resolver probe). The cluster
# is deleted at the end and again on exit. A kind node is a container on the
# machine that runs kind, so every node-side fault is a docker exec into that
# container. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync and a 32 MiB quota: the lab cluster
# is disposable and a runner's disk is slow, so the fsync is skipped. Never set it
# on a cluster whose data you need.
#
# Tools. kind v0.33.0 and kubectl v1.37.2 are downloaded at a pinned release by the
# harness and checked against the SHA-256 their projects publish before they are
# used; a mismatch stops this script (the guard after the setup step is outside any
# heredoc, so it does stop it). Third-party images are pinned by digest. Docker,
# curl, openssl and python3 are taken from the machine. No command here prints a
# public address, so nothing is filtered.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine. The steps
# that fail on purpose are labelled "expected", and each inject is a deliberate
# fault in the lab cluster only.
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
trap 'bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

fix_01() {
  g_each <<'CMD'
docker exec pg-gauntlet-control-plane crictl logs "$(docker exec pg-gauntlet-control-plane crictl ps -a --name kube-apiserver -q | head -n 1)" 2>&1 | head -n 2
docker exec pg-gauntlet-control-plane grep -n 'allow-priv' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD
  g_run <<'CMD'
docker exec pg-gauntlet-control-plane sed -i 's/--allow-priviliged=true/--allow-privileged=true/' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD
  g_each <<'CMD'
docker exec pg-gauntlet-control-plane grep -n 'allow-priv' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD
}

fix_02() {
  g_each <<'CMD'
docker exec pg-gauntlet-control-plane ls /etc/kubernetes/manifests /root
CMD
  g_run <<'CMD'
docker exec pg-gauntlet-control-plane mv /root/kube-scheduler.yaml /etc/kubernetes/manifests/kube-scheduler.yaml
CMD
}

fix_03() {
  g_each <<'CMD'
ETCDCTL="kubectl -n kube-system exec etcd-pg-gauntlet-control-plane -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
$ETCDCTL alarm list
$ETCDCTL endpoint status -w json | grep -o '"dbSize[A-Za-z]*":[0-9]*'
kubectl -n g-s03 get configmap
REV=$($ETCDCTL endpoint status -w json | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2); echo "current revision: $REV"
$ETCDCTL compact "$REV"
$ETCDCTL defrag
$ETCDCTL endpoint status -w json | grep -o '"dbSize[A-Za-z]*":[0-9]*'
$ETCDCTL alarm list
$ETCDCTL alarm disarm
$ETCDCTL alarm list
kubectl -n g-s03 create configmap another --from-literal=k=v
kubectl -n g-s03 delete configmap another
CMD
}

fix_04() {
  g_each <<'CMD'
kubectl get lease pg-gauntlet-worker -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
date -u +'now: %FT%TZ'
docker exec pg-gauntlet-worker systemctl is-active kubelet
CMD
  g_each <<'CMD'
docker exec pg-gauntlet-worker systemctl start kubelet
docker exec pg-gauntlet-worker systemctl is-active kubelet
CMD
}

fix_05() {
  g_each <<'CMD'
docker exec pg-gauntlet-worker ls /etc/cni/net.d /opt/cni/bin
docker exec pg-gauntlet-worker cat /etc/cni/net.d/05-g-broken.conflist
CMD
  g_run <<'CMD'
docker exec pg-gauntlet-worker rm /etc/cni/net.d/05-g-broken.conflist
CMD
}

fix_06() {
  g_each <<'CMD'
kubectl get node pg-gauntlet-worker -o jsonpath='{.status.nodeInfo.architecture}{"\n"}'
kubectl -n g-s06 get pod demo -o jsonpath='{.spec.containers[0].image}{"\n"}'
docker buildx imagetools inspect busybox@sha256:bd44eb136a95dcc8dc58995e43abc40a413f2e8e3d4a2aae6bccbe94686acb05 --format '{{.Image.OS}}/{{.Image.Architecture}}{{"\n"}}'
docker buildx imagetools inspect busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 --format '{{.Manifest.MediaType}}{{"\n"}}{{range .Manifest.Manifests}}{{.Platform.OS}}/{{.Platform.Architecture}}{{"\n"}}{{end}}' | sort -u
CMD
  g_run <<'CMD'
kubectl -n g-s06 set image pod/demo app=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
CMD
}

fix_07() {
  g_run <<'CMD'
A="$(dirname "$KUBECONFIG")/work/07"
CMD
  g_each <<'CMD'
openssl x509 -in "$A/alice.crt" -noout -subject -enddate
date -u +'now: %FT%TZ'
openssl req -new -key "$A/alice.key" -subj "/CN=alice" -out "$A/alice-renewed.csr"
CMD
  g_run <<'CMD'
kubectl apply -f - <<YAML
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata: {name: alice-renewed}
spec:
  request: $(base64 < "$A/alice-renewed.csr" | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 3600
  usages: [client auth]
YAML
CMD
  g_each <<'CMD'
kubectl certificate approve alice-renewed
kubectl wait csr/alice-renewed --for=jsonpath='{.status.certificate}' --timeout=60s
kubectl get csr alice-renewed -o jsonpath='{.status.certificate}' | base64 -d > "$A/alice.crt"
kubectl config --kubeconfig "$A/alice.kubeconfig" set-credentials alice --client-certificate="$A/alice.crt" --client-key="$A/alice.key" --embed-certs=true
kubectl --kubeconfig "$A/alice.kubeconfig" get pods -n g-s07
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject (deliberate)"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and symptom"
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$(printf %02d "$n")"
  echo "## scenario $n: check"
  h check "$n" || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n fixed"
  echo "## scenario $n: reset"
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
openssl version | cut -d' ' -f1,2
CMD

echo '## step 2: set up the core pack with scenarios 1 to 7 (kind and kubectl are downloaded and checked here)'
g_timer_start
printf '$ g-gauntlet.sh setup core 1 2 3 4 5 6 7\n'
bash "$H" setup core 1 2 3 4 5 6 7
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools in use, the cluster and the scenarios'
g_each <<'CMD'
kind version
kubectl version --client | head -n 1
kubectl config get-contexts -o name
kubectl get nodes
CMD
h list

for n in 1 2 3 4 5 6 7; do scenario "$n"; done

echo '## the footprint, then cleanup'
g_footprint
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
printf '$ g-gauntlet.sh teardown\n'
bash "$H" teardown
echo
leftover=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')
g_check 'no pg-gauntlet container is left' test "$leftover" = 0
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
