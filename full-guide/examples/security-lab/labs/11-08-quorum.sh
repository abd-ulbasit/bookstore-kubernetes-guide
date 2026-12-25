#!/usr/bin/env bash
# Chapter 11.08, sections 7 to 9, run: quorum and member drills on three etcd
# containers. Tier A, on one machine with Docker.
#
# What it shows, as steps 7a to 9d:
#   7a  a small CA and one certificate per member, from openssl
#   7b  three standalone etcd containers (the registry.k8s.io/etcd release
#       that kubeadm 1.37 and the kind v0.33.0 node image use, by digest) on
#       the Docker network "kind", with client and peer TLS
#   7c  a one-node kind cluster whose API server uses the three containers as
#       external etcd (a kubeadm etcd.external patch), so the API server's side
#       of each fault can be read
#   7d  a snapshot, checked with etcdutl
#   8a  one follower stopped: quorum kept, writes and the API server go on
#   8b  the leader killed: the leader ID and the writes, with timestamps; then
#       a planned leader transfer with move-leader
#   8c  a member lost for good: removed, re-added as a learner (two deliberate
#       failures), promoted
#   9a  two of three members stopped: writes and linearizable reads fail,
#       reads with --consistency=s are answered, the API server's errors
#   9b  all three members' data gone: the same snapshot restored on each,
#       a new cluster ID, and the API server on the restored data
#   9c  the footprint of it all (docker stats, memory pressure)
#   9d  clean up
#
# It creates three containers named p11-08-etcd1 to p11-08-etcd3, one kind
# cluster named p11-08-ext, and a temporary directory, and removes them all on
# exit. The kubectl context must be that cluster's (it starts with kind-);
# the script never touches another cluster, and nothing reaches a cloud. The
# only outbound traffic is the pull of the etcd image and of the kind node image.
#
# The cluster's own namespaces are p11-08-*, labelled restricted. No workload
# runs in them; the Pod baseline of chapter 01.01 has no Pod to apply to. The
# etcd containers get its Docker counterpart: a non-root user, a read-only root
# filesystem, all capabilities dropped, no-new-privileges, the default seccomp
# profile and a memory limit.
#
# fsync: etcd is started with --unsafe-no-fsync because these clusters are
# disposable and the lab host's disk is slow. A kind cluster with an external
# etcd has no local etcd, so the harness's etcd.local.extraArgs patch cannot
# be applied (kubeadm rejects local and external together); the flag goes to
# the member containers instead.
#
# Needs a Linux host with GNU coreutils: step 8b uses GNU date for millisecond
# timestamps (date +%T.%3N and +%s%N, which macOS date does not support) and
# step 9c reads /proc/pressure/memory. The recorded run used Ubuntu. Also needs
# docker, kind, kubectl, jq, openssl and python3 with PyYAML. No tool is
# downloaded. Run it from anywhere inside the repository, as a user other than
# root: the etcd containers run as your UID and GID, and the script exits if
# that is root.
set +e

IMG='registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5'
NET=kind
CLUSTER=p11-08-ext
GUIDE=$(cd "$(dirname "$0")/../../.." && pwd)
KINDCFG=$GUIDE/examples/security-lab/kind/cluster-restricted-default.yaml
[ -f "$KINDCFG" ] || { echo "cannot find the guide's kind config" >&2; exit 2; }
for t in docker kind kubectl jq openssl python3; do
  command -v $t >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[ "$(id -u)" != 0 ] || { echo "run as a non-root user: the etcd containers use your UID" >&2; exit 2; }

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
ts() { date +%T.%3N; }

base=${LAB_WORK:-}
{ [ -d "$base" ] && [ -w "$base" ]; } || base=${TMPDIR:-/tmp}
work=$(mktemp -d -p "$base")
[ -d "$work" ] || { echo "cannot make a work directory" >&2; exit 2; }
created_net=0
cleanup() {
  kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 p11-08-spare >/dev/null 2>&1
  [ "$created_net" = 1 ] && docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 >/dev/null 2>&1
kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
docker network inspect "$NET" >/dev/null 2>&1 || { docker network create "$NET" >/dev/null && created_net=1; }

UIDGID="$(id -u):$(id -g)"
HARDEN="--user $UIDGID --read-only --cap-drop ALL --security-opt no-new-privileges --memory 384m --pids-limit 512"
EPS=https://p11-08-etcd1:2379,https://p11-08-etcd2:2379,https://p11-08-etcd3:2379
VIA=p11-08-etcd1
EP=
TOKEN=p11-08-token-1
IC=p11-08-etcd1=https://p11-08-etcd1:2380,p11-08-etcd2=https://p11-08-etcd2:2380,p11-08-etcd3=https://p11-08-etcd3:2380
export work NET IMG HARDEN EPS TOKEN IC

# etcdctl runs inside the member container named by $VIA, with the client
# certificate; EP picks one endpoint when a command needs exactly one. etcdctl
# and etcd log in JSON on stderr; those lines are dropped so the transcript
# shows the tables and the errors.
etcdctl() {
  local rc
  docker exec -e ETCDCTL_ENDPOINTS="${EP:-$EPS}" -e ETCDCTL_CACERT=/pki/ca.crt \
    -e ETCDCTL_CERT=/pki/client.crt -e ETCDCTL_KEY=/pki/client.key "$VIA" etcdctl "$@" 2> "$work/ctl.err"
  rc=$?
  grep -v '^{"level":"\(warn\|info\)"' "$work/ctl.err" >&2
  return $rc
}
# etcdutl works on files, so it runs in a throwaway container of the same
# image with the data directory and the snapshot mounted.
etcdutl() {
  docker run --rm $HARDEN -v "$work/data/$MEMBER:/data" -v "$work/backup.db:/backup.db:ro" \
    --entrypoint /usr/local/bin/etcdutl "$IMG" "$@"
}
leader_name() {
  etcdctl endpoint status -w json 2>/dev/null |
    jq -r '.[] | select(.Status.leader == .Status.header.member_id) | .Endpoint' |
    sed -E 's#https://([^:]+):.*#\1#'
}
wait_ok() { local i; for i in $(seq 1 60); do etcdctl put p11-08/ready ok --command-timeout=2s >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# Docker's DNS can lag for a moment after a container is re-created under the
# same name, so wait until one endpoint answers before the next step uses it.
wait_ep() { local i; for i in $(seq 1 60); do EP=$1 etcdctl endpoint health --command-timeout=2s >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# Start one member: NAME STATE INITIAL_CLUSTER TOKEN. Used by the restore and
# the replacement, which print the same command the first start prints.
start_member() {
  mkdir -p "$work/data/$1"
  docker run -d --name "$1" --network "$NET" $HARDEN -v "$work/pki:/pki:ro" -v "$work/data/$1:/data" "$IMG" \
    /usr/local/bin/etcd --name "$1" --data-dir /data/etcd \
    --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls "https://$1:2379" \
    --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls "https://$1:2380" \
    --initial-cluster "$3" --initial-cluster-state "$2" --initial-cluster-token "$4" \
    --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file "/pki/$1.crt" --key-file "/pki/$1.key" \
    --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file "/pki/$1.crt" --peer-key-file "/pki/$1.key" \
    --unsafe-no-fsync >/dev/null
}
export -f start_member

echo '## step 7a: a CA and one certificate per member'
mkdir -p "$work/pki" "$work/data"
run <<'CMD'
cd "$work/pki"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-08-etcd-ca" -out ca.crt
for n in p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 p11-08-etcd4; do
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $n.key 2>/dev/null
  openssl req -new -key $n.key -subj "/CN=$n" -out $n.csr
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
    -extfile <(printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' $n) -out $n.crt 2>/dev/null
done
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out client.key 2>/dev/null
openssl req -new -key client.key -subj "/CN=p11-08-client" -out client.csr
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
  -extfile <(printf 'extendedKeyUsage=clientAuth\n') -out client.crt 2>/dev/null
ls *.crt
openssl x509 -in p11-08-etcd1.crt -noout -subject -ext subjectAltName,extendedKeyUsage
CMD
# The API server gets the CA and the client pair only, never a member key.
mkdir -p "$work/pki-apiserver"
cp "$work/pki/ca.crt" "$work/pki/client.crt" "$work/pki/client.key" "$work/pki-apiserver/"

echo '## step 7b: three etcd members on one Docker network'
run <<'CMD'
docker pull --quiet "$IMG" | sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#'
echo "$HARDEN"
echo "$IC"
CMD
run <<'CMD'
for n in 1 2 3; do
  mkdir -p "$work/data/p11-08-etcd$n"
  docker run -d --name p11-08-etcd$n --network "$NET" $HARDEN \
    -v "$work/pki:/pki:ro" -v "$work/data/p11-08-etcd$n:/data" "$IMG" \
    /usr/local/bin/etcd --name p11-08-etcd$n --data-dir /data/etcd \
    --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls https://p11-08-etcd$n:2379 \
    --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls https://p11-08-etcd$n:2380 \
    --initial-cluster "$IC" --initial-cluster-state new --initial-cluster-token "$TOKEN" \
    --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file /pki/p11-08-etcd$n.crt --key-file /pki/p11-08-etcd$n.key \
    --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file /pki/p11-08-etcd$n.crt --peer-key-file /pki/p11-08-etcd$n.key \
    --unsafe-no-fsync >/dev/null
done
docker ps --filter name=p11-08-etcd --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' | sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#'
CMD
wait_ok
run <<'CMD'
etcdctl member list -w table
etcdctl endpoint status -w table
etcdctl endpoint health -w table
CMD
run <<'CMD'
etcdctl put /demo/row survives-member-loss
etcdctl put /demo/before-snapshot yes
etcdctl get /demo/ --prefix
CMD

echo '## step 7c: a one-node kind cluster that uses the three containers as its etcd'
KIND_OK=0
cat > "$work/etcd-external-patch.yaml" <<'YAML'
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
etcd:
  external:
    endpoints:
      - https://p11-08-etcd1:2379
      - https://p11-08-etcd2:2379
      - https://p11-08-etcd3:2379
    caFile: /etc/kubernetes/etcd-client/ca.crt
    certFile: /etc/kubernetes/etcd-client/client.crt
    keyFile: /etc/kubernetes/etcd-client/client.key
YAML
python3 -I - "$KINDCFG" "$GUIDE" "$work" "$CLUSTER" <<'PY'
import sys, yaml
src, guide, work, name = sys.argv[1:5]
cfg = yaml.safe_load(open(src))
cfg["name"] = name
node = cfg["nodes"][0]
for m in node["extraMounts"]:
    m["hostPath"] = guide + "/" + m["hostPath"]
node["extraMounts"].append({"hostPath": work + "/pki-apiserver",
                            "containerPath": "/etc/kubernetes/etcd-client", "readOnly": True})
node["kubeadmConfigPatches"].append(open(work + "/etcd-external-patch.yaml").read())
yaml.safe_dump(cfg, open(work + "/kind.yaml", "w"), sort_keys=False)
PY
run <<'CMD'
cat "$work/etcd-external-patch.yaml"
CMD
run <<'CMD'
kind create cluster --name "$CLUSTER" --config "$work/kind.yaml" --kubeconfig "$work/kubeconfig" --wait 180s 2>&1 | grep -E '^ ✓|^Set kubectl' 
CMD
ctx=$(kubectl --kubeconfig "$work/kubeconfig" config current-context 2>/dev/null)
case "$ctx" in
  kind-p11-08-*)
    KIND_OK=1
    export KUBECONFIG="$work/kubeconfig"
    run <<'CMD'
kubectl config current-context
kubectl get nodes
kubectl -n kube-system get pods -l component=etcd
kubectl -n kube-system get pod -l component=kube-apiserver -o yaml | grep -E 'etcd-(servers|cafile|certfile|keyfile)'
CMD
    run <<'CMD'
kubectl create namespace p11-08-before-snapshot
kubectl label namespace p11-08-before-snapshot pod-security.kubernetes.io/enforce=restricted
etcdctl get /registry/namespaces/p11-08-before-snapshot --keys-only
etcdctl get /registry/ --prefix --keys-only | grep -c .
CMD
    ;;
  *) echo "the kind cluster did not come up (context: '$ctx'); the API server steps are skipped" ;;
esac

echo '## step 7d: a snapshot, taken from one member'
run <<'CMD'
EP=https://p11-08-etcd1:2379 etcdctl snapshot save /data/backup.db
cp "$work/data/p11-08-etcd1/backup.db" "$work/backup.db"
MEMBER=p11-08-etcd1 etcdutl snapshot status /backup.db -w table
CMD

echo '## step 8a: one follower stopped, quorum kept'
LEADER=$(leader_name)
for n in 1 2 3; do [ "p11-08-etcd$n" != "$LEADER" ] && FOLLOWER=p11-08-etcd$n && break; done
VIA=$LEADER
export LEADER FOLLOWER
run <<'CMD'
echo "leader: $LEADER, stopping the follower $FOLLOWER"
docker stop $FOLLOWER >/dev/null
etcdctl endpoint health -w table --command-timeout=3s
CMD
run <<'CMD'
etcdctl put /demo/after-snapshot written-with-two-of-three
etcdctl get /demo/after-snapshot
etcdctl member list -w table
CMD
if [ "$KIND_OK" = 1 ]; then
  run <<'CMD'
kubectl create namespace p11-08-after-snapshot
kubectl label namespace p11-08-after-snapshot pod-security.kubernetes.io/enforce=restricted
kubectl get --raw '/readyz?verbose' | grep -E 'etcd|readyz check'
CMD
fi
run <<'CMD'
docker start $FOLLOWER >/dev/null
sleep 5
etcdctl endpoint status -w table
CMD

echo '## step 8b: the leader killed, then moved on purpose'
LEADER=$(leader_name)
for n in 1 2 3; do [ "p11-08-etcd$n" != "$LEADER" ] && VIA=p11-08-etcd$n && break; done
export LEADER VIA
run <<'CMD'
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
CMD
run <<'CMD'
echo "$(ts) killing the leader $LEADER"
docker kill "$LEADER" >/dev/null
t0=$(date +%s%N)
for i in $(seq 1 60); do
  if out=$(etcdctl put "probe/$i" "$i" --command-timeout=1s 2>&1); then r=ok; else r="failed: $(echo "$out" | tail -1 | cut -c1-70)"; fi
  printf '%s +%5dms put probe/%s %s\n' "$(ts)" $(( ($(date +%s%N) - t0) / 1000000 )) "$i" "$r"
  [ "$r" = ok ] && break
  sleep 0.2
done
CMD
run <<'CMD'
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
etcdctl endpoint health -w table --command-timeout=3s
CMD
run <<'CMD'
docker start "$LEADER" >/dev/null
sleep 6
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm) index=\(.Status.raftIndex)"'
CMD
NEWLEADER=$(leader_name)
for n in 1 2 3; do [ "p11-08-etcd$n" != "$NEWLEADER" ] && TARGET=p11-08-etcd$n && break; done
TARGET_ID=$(etcdctl member list -w json | jq -r --arg n "$TARGET" '.members[] | select(.name == $n) | .ID' | xargs printf '%x')
export NEWLEADER TARGET TARGET_ID
run <<'CMD'
echo "the leader is $NEWLEADER; moving leadership to $TARGET ($TARGET_ID)"
EP=https://$NEWLEADER:2379 etcdctl move-leader "$TARGET_ID"
sleep 2
etcdctl endpoint status -w json | jq -r '.[] | "\(.Endpoint) leader=\(.Status.leader == .Status.header.member_id) term=\(.Status.raftTerm)"'
CMD

echo '## step 8c: a member lost for good, replaced through a learner'
VIA=p11-08-etcd1
LOST=p11-08-etcd3
[ "$(leader_name)" = "$LOST" ] && { LOST=p11-08-etcd2; }
for n in 1 2 3; do [ "p11-08-etcd$n" != "$LOST" ] && VIA=p11-08-etcd$n && break; done
LOST_ID=$(etcdctl member list -w json | jq -r --arg n "$LOST" '.members[] | select(.name == $n) | .ID' | xargs printf '%x')
export LOST LOST_ID VIA
run <<'CMD'
echo "losing $LOST ($LOST_ID): container and data directory gone"
docker rm -f "$LOST" >/dev/null
rm -rf "${work:?}/data/${LOST:?}"
etcdctl member list -w table
etcdctl endpoint health -w table --command-timeout=3s
CMD
run <<'CMD'
etcdctl member remove "$LOST_ID"
etcdctl member list -w table
CMD
# The client's endpoint list drops the lost member until its replacement is up.
EPS=$(printf 'https://%s:2379\n' p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 | grep -v "$LOST" | paste -sd, -)
run <<'CMD'
etcdctl member add "$LOST" --learner --peer-urls="https://$LOST:2380"
etcdctl member list -w table
CMD
echo '# deliberate: a second learner is refused, the default limit is one (--max-learners)'
run <<'CMD'
etcdctl member add p11-08-spare --learner --peer-urls=https://p11-08-spare:2380
CMD
NEW_ID=$(etcdctl member list -w json | jq -r '.members[] | select(.isLearner == true) | .ID' | xargs printf '%x')
export NEW_ID
echo '# deliberate: a learner that was registered but never started cannot be promoted'
run <<'CMD'
etcdctl member promote "$NEW_ID"
CMD
export IC TOKEN
run <<'CMD'
mkdir -p "$work/data/$LOST"
docker run -d --name "$LOST" --network "$NET" $HARDEN \
  -v "$work/pki:/pki:ro" -v "$work/data/$LOST:/data" "$IMG" \
  /usr/local/bin/etcd --name "$LOST" --data-dir /data/etcd \
  --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls "https://$LOST:2379" \
  --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls "https://$LOST:2380" \
  --initial-cluster "$IC" --initial-cluster-state existing --initial-cluster-token "$TOKEN" \
  --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file "/pki/$LOST.crt" --key-file "/pki/$LOST.key" \
  --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file "/pki/$LOST.crt" --peer-key-file "/pki/$LOST.key" \
  --unsafe-no-fsync >/dev/null
CMD
run <<'CMD'
for i in $(seq 1 30); do
  if out=$(etcdctl member promote "$NEW_ID" 2>&1); then echo "$(ts) try $i: $out"; break; fi
  echo "$(ts) try $i: $out" | cut -c1-110
  sleep 1
done
etcdctl member list -w table
CMD
EPS=https://p11-08-etcd1:2379,https://p11-08-etcd2:2379,https://p11-08-etcd3:2379
wait_ep https://p11-08-etcd3:2379
run <<'CMD'
etcdctl endpoint status -w table
etcdctl get /demo/ --prefix
CMD

echo '## step 9a: two of three members stopped, quorum lost'
SURVIVOR=p11-08-etcd3
STOPPED="p11-08-etcd1 p11-08-etcd2"
VIA=$SURVIVOR
EP=https://$SURVIVOR:2379
export SURVIVOR STOPPED VIA EP
run <<'CMD'
docker kill $STOPPED >/dev/null
sleep 3
etcdctl endpoint status -w table
etcdctl endpoint health -w table --command-timeout=3s
CMD
echo '# deliberate: a write needs a quorum'
run <<'CMD'
etcdctl put /demo/during-loss never-committed --command-timeout=5s
CMD
echo '# deliberate: a default (linearizable) read needs a quorum too'
run <<'CMD'
etcdctl get /demo/row --command-timeout=5s
CMD
run <<'CMD'
etcdctl get /demo/ --prefix --consistency=s --command-timeout=5s
CMD
if [ "$KIND_OK" = 1 ]; then
  echo '# the API server while the quorum is lost'
  run <<'CMD'
kubectl --request-timeout=75s create namespace p11-08-during-loss
kubectl --request-timeout=20s get namespace
kubectl get --raw '/livez/etcd'
kubectl get --raw '/readyz?verbose' 2>&1 | grep -o '\[[-+]\]etcd[a-z-]* [a-z ]*'
kubectl get --raw '/api/v1/namespaces?resourceVersion=0&limit=500' | jq -r '.items[].metadata.name' | grep p11-08
CMD
fi
run <<'CMD'
docker start $STOPPED >/dev/null
sleep 8
etcdctl endpoint health -w table --command-timeout=3s
EP= etcdctl put /demo/after-recovery written-after-quorum-returned
CMD
EP=
VIA=p11-08-etcd1

echo '## step 9b: every member lost, the same snapshot restored on all three'
run <<'CMD'
EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep -E 'ClusterID|"Revision"'
etcdctl get /demo/ --prefix --keys-only
MEMBER=p11-08-etcd1 etcdutl snapshot status /backup.db -w json | jq -c '{revision, totalKey, hash}'
CMD
OLD_CLUSTER=$(EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep ClusterID | grep -o '[0-9]*$')
export OLD_CLUSTER
run <<'CMD'
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 >/dev/null
rm -rf "${work:?}/data"/p11-08-etcd*/etcd
ls "$work/data"/p11-08-etcd1
CMD
TOKEN=p11-08-token-2
export TOKEN
run <<'CMD'
for n in 1 2 3; do
  MEMBER=p11-08-etcd$n etcdutl snapshot restore /backup.db --name p11-08-etcd$n \
    --initial-cluster "$IC" --initial-cluster-token "$TOKEN" \
    --initial-advertise-peer-urls https://p11-08-etcd$n:2380 \
    --data-dir /data/etcd --bump-revision 1000000 --mark-compacted 2>&1 | grep -c 'restored snapshot' | sed "s/^/p11-08-etcd$n restored: /"
done
CMD
run <<'CMD'
for n in 1 2 3; do start_member p11-08-etcd$n new "$IC" "$TOKEN"; done
docker ps --filter name=p11-08-etcd --format '{{.Names}} {{.Status}}'
CMD
wait_ok
run <<'CMD'
etcdctl member list -w table
etcdctl get /demo/ --prefix
etcdctl get /demo/after-snapshot
etcdctl get /demo/after-recovery
CMD
NEW_CLUSTER=$(EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep ClusterID | grep -o '[0-9]*$')
export NEW_CLUSTER
run <<'CMD'
echo "cluster ID before: $OLD_CLUSTER"
echo "cluster ID after:  $NEW_CLUSTER"
EP=https://p11-08-etcd1:2379 etcdctl endpoint status -w fields | grep -E '"Revision"|RaftTerm'
CMD
if [ "$KIND_OK" = 1 ]; then
  echo '# the API server on the restored data'
  for i in $(seq 1 40); do kubectl --request-timeout=10s get namespace >/dev/null 2>&1 && break; sleep 3; done
  run <<'CMD'
kubectl --request-timeout=20s get namespace | grep p11-08
kubectl get --raw '/readyz' ; echo
CMD
fi

echo '## step 9c: footprint'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter name=p11-08 -q)
cat /proc/pressure/memory
CMD

echo '## step 9d: clean up'
run <<'CMD'
kind delete cluster --name "$CLUSTER"
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3
docker ps -a --filter name=p11-08 --format '{{.Names}}' | grep -c . || true
CMD
echo '## done'
