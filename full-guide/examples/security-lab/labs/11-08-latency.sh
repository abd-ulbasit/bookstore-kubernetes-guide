#!/usr/bin/env bash
# Chapter 11.08, steps 10a to 10h, run: Raft metrics read before and while
# one etcd member's traffic is delayed with tc netem. Tier A, on one machine
# with Docker. No Kubernetes cluster is involved.
#
# What it shows, as steps 10a to 10h:
#   10a  three etcd members as containers (the release of 11-08-quorum.sh, by
#        digest) with the metrics listener and the extensive gRPC histograms
#        on, and the write-ahead log's fsync left ON
#   10b  a helper image with tc (Alpine, by digest, one pinned package) and
#        a check that tc netem works on this kernel; the helper is refused
#        without NET_ADMIN (deliberate)
#   10c  the baseline: leader changes, failed proposals, WAL fsync, server-
#        side Put latency and the peer round-trip histogram, read from
#        /metrics over a window of 35 seconds
#   10d  150 ms added to a follower's outgoing traffic (the election timeout
#        is 1000 ms): writes through the other follower, and through the slow
#        one, and the same metrics
#   10e  150 ms added to the leader's outgoing traffic
#   10f  1500 ms added to the leader's outgoing traffic, longer than the
#        election timeout, for a few seconds: what the leader-change counter
#        and the failed proposals do
#   10g  the footprint (docker stats, memory pressure)
#   10h  clean up
#
# It creates three containers named p11-08-etcd1 to p11-08-etcd3, a Docker
# network named p11-08-net, an image named p11-08-nettools:local and a
# temporary directory, and removes them all on exit. It makes no kind cluster
# and never reads a kubectl context, so it cannot touch one. Nothing reaches a
# cloud. The only outbound traffic is the pull of the etcd and Alpine images
# and the apk download of one package while the helper image is built.
#
# Do not run this script and 11-08-quorum.sh at the same time on one Docker
# host: both name their members p11-08-etcd1 to p11-08-etcd3, and each one
# removes those names when it starts and when it exits.
#
# No Pod runs here, so the Pod baseline has nothing to apply to; the etcd
# containers get its Docker counterpart: a non-root user, a read-only root
# filesystem, all capabilities dropped, no-new-privileges, the default seccomp
# profile and a memory limit. The helper that changes a qdisc is the one
# exception: tc needs NET_ADMIN, and docker run gives a capability only to
# root inside the container, so it runs as root with every capability dropped
# but that one, in the network namespace of one member and nothing else. It
# lives for one command at a time.
#
# fsync: unlike 11-08-quorum.sh, the members run WITHOUT --unsafe-no-fsync.
# With that flag etcd skips the per-write fdatasync, so the count of the
# histogram this lab reads (etcd_disk_wal_fsync_duration_seconds) would stop
# growing with writes (only the directory fsyncs at WAL creation and segment
# cut would still be observed). The clusters are
# still disposable and the data lives in a temporary directory.
#
# Needs a Linux host with GNU coreutils and a kernel that has the sch_netem
# qdisc (step 10b checks it and says so if not; the later steps are then
# skipped). Also docker, jq, openssl and python3. Nothing is downloaded but
# the images. Run it from anywhere inside the repository, as a user other
# than root: the etcd containers run as your UID and GID.
set +e

IMG='registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5'
ALPINE='alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2' # alpine 3.23
TC_PKG='iproute2-tc=6.17.0-r0' # Alpine 3.23 main, 2026-12-21
HELPER=p11-08-nettools:local
NET=p11-08-net
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in docker jq openssl python3; do
  command -v $t >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done
[ "$(id -u)" != 0 ] || { echo "run as a non-root user: the etcd containers use your UID" >&2; exit 2; }

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

base=${LAB_WORK:-}
{ [ -d "$base" ] && [ -w "$base" ]; } || base=${TMPDIR:-/tmp}
work=$(mktemp -d -p "$base")
[ -d "$work" ] || { echo "cannot make a work directory" >&2; exit 2; }
cleanup() {
  docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  docker rmi "$HELPER" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
cleanup_stale() { docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3 >/dev/null 2>&1; docker network rm "$NET" >/dev/null 2>&1; docker rmi "$HELPER" >/dev/null 2>&1; }
cleanup_stale
docker network create "$NET" >/dev/null || { echo "cannot create the Docker network" >&2; exit 2; }

UIDGID="$(id -u):$(id -g)"
HARDEN="--user $UIDGID --read-only --cap-drop ALL --security-opt no-new-privileges --memory 384m --pids-limit 512"
NETSAFE="--rm --read-only --cap-drop ALL --security-opt no-new-privileges --memory 32m --pids-limit 32"
EPS=https://p11-08-etcd1:2379,https://p11-08-etcd2:2379,https://p11-08-etcd3:2379
IC=p11-08-etcd1=https://p11-08-etcd1:2380,p11-08-etcd2=https://p11-08-etcd2:2380,p11-08-etcd3=https://p11-08-etcd3:2380
VIA=p11-08-etcd1
EP=
mkdir -p "$work/pki" "$work/data" "$work/m"
export work NET IMG HARDEN EPS IC HELPER NETSAFE

# etcdctl runs inside the member container named by $VIA, with the client
# certificate; EP picks one endpoint when a command needs exactly one. The
# JSON log lines on stderr are dropped so the transcript shows the tables.
etcdctl() {
  local rc
  docker exec -e ETCDCTL_ENDPOINTS="${EP:-$EPS}" -e ETCDCTL_CACERT=/pki/ca.crt \
    -e ETCDCTL_CERT=/pki/client.crt -e ETCDCTL_KEY=/pki/client.key "$VIA" etcdctl "$@" 2> "$work/ctl.err"
  rc=$?
  grep -v '^{"level":"\(warn\|info\)"' "$work/ctl.err" >&2
  return $rc
}
# One line per endpoint: its name, whether it leads, and its Raft term.
roles() {
  etcdctl endpoint status -w json 2>/dev/null |
    jq -r '.[] | "\(.Endpoint) \(if .Status.leader == .Status.header.member_id then "leader" else "follower" end), term \(.Status.raftTerm)"' |
    sed -E 's#https://([^:]+):[0-9]+#\1#' | sort
}
leader_name() {
  etcdctl endpoint status -w json 2>/dev/null |
    jq -r '.[] | select(.Status.leader == .Status.header.member_id) | .Endpoint' |
    sed -E 's#https://([^:]+):.*#\1#'
}
wait_ok() { local i; for i in $(seq 1 60); do etcdctl put p11-08/ready ok --command-timeout=2s >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# tc changes the qdisc of eth0 in the network namespace of member $1: egress
# only, so it delays what that member sends, not what it receives.
tcm() { local m=$1; shift; docker run $NETSAFE --user 0:0 --cap-add NET_ADMIN --network container:$m "$HELPER" tc "$@"; }
# The same helper without the capability, as an ordinary user.
tc_plain() { local m=$1; shift; docker run $NETSAFE --user 65534:65534 --network container:$m "$HELPER" tc "$@"; }
# /metrics of member $1 on its loopback metrics listener (the way kubeadm
# exposes etcd's), read from a helper in the same network namespace.
metrics() { docker run $NETSAFE --user 65534:65534 --network container:$1 "$HELPER" wget -q -O- http://127.0.0.1:2381/metrics; }
# Keep the metrics of all three members under a label.
snap() { local n; for n in 1 2 3; do metrics p11-08-etcd$n > "$work/m/$1.$n" 2>/dev/null; done; }
# N writes, one etcdctl call each, through member $2 only (it is the client's
# endpoint, and the client runs inside that container).
puts() {
  local VIA=$2 EP=https://$2:2379 i ok=0 bad=0
  for i in $(seq 1 $1); do
    if etcdctl put "p11-08/k$i" "v$i-$RANDOM" --command-timeout=${3:-8s} >/dev/null 2>&1; then ok=$((ok+1)); else bad=$((bad+1)); fi
  done
  echo "$ok writes accepted, $bad failed, through $2"
}

# Deltas between two snapshots, per member: leader changes, failed
# proposals, WAL fsync, the server's Put latency and the peer round-trip
# histogram (its bucket upper bounds are in the metric's definition).
cat > "$work/sum.py" <<'PY'
import re, sys
pre, post, to_only = sys.argv[1], sys.argv[2], sys.argv[3]
names = dict(a.split("=") for a in sys.argv[4:])
def load(p):
    d = {}
    try:
        lines = open(p).read().splitlines()
    except OSError:
        return d
    for line in lines:
        m = re.match(r'^([A-Za-z_:][\w:]*)(?:\{(.*)\})? (\S+)$', line)
        if line.startswith("#") or not m:
            continue
        labels = tuple(sorted(re.findall(r'(\w+)="([^"]*)"', m.group(2) or "")))
        d[(m.group(1), labels)] = float(m.group(3))
    return d
def total(d, name, want=()):
    return sum(v for (n, l), v in d.items() if n == name and all(w in l for w in want))
def hist(b, a, name, want=()):
    cnt = total(a, name + "_count", want) - total(b, name + "_count", want)
    sm = total(a, name + "_sum", want) - total(b, name + "_sum", want)
    les = {}
    for (n, l), v in a.items():
        if n == name + "_bucket" and all(w in l for w in want):
            le = dict(l)["le"]
            les[le] = les.get(le, 0) + v - b.get((n, l), 0)
    def q(p):
        for le in sorted(les, key=lambda x: float("inf") if x == "+Inf" else float(x)):
            if les[le] >= p * cnt:
                return "above the last bucket" if le == "+Inf" else "%gms" % (float(le) * 1000)
        return "-"
    return cnt, sm, q(0.5), q(0.99)
for n in (1, 2, 3):
    b, a = load("%s.%d" % (pre, n)), load("%s.%d" % (post, n))
    if not a:
        print("p11-08-etcd%d: no metrics" % n)
        continue
    role = "leader" if total(a, "etcd_server_is_leader") == 1 else "follower"
    print("p11-08-etcd%d (%s): leader changes seen %d (+%d), failed proposals +%d, committed +%d" % (
        n, role, total(a, "etcd_server_leader_changes_seen_total"),
        total(a, "etcd_server_leader_changes_seen_total") - total(b, "etcd_server_leader_changes_seen_total"),
        total(a, "etcd_server_proposals_failed_total") - total(b, "etcd_server_proposals_failed_total"),
        total(a, "etcd_server_proposals_committed_total") - total(b, "etcd_server_proposals_committed_total")))
    c, s, p50, p99 = hist(b, a, "etcd_disk_wal_fsync_duration_seconds")
    print("  wal fsync        n=+%d mean=%.2fms median<=%s p99<=%s" % (c, s / c * 1000 if c else 0, p50, p99))
    c, s, p50, p99 = hist(b, a, "grpc_server_handling_seconds", (("grpc_method", "Put"),))
    if c:
        print("  Put, server side n=+%d mean=%.1fms median<=%s p99<=%s" % (c, s / c * 1000, p50, p99))
    for to, name in sorted(names.items(), key=lambda x: x[1]):
        if to_only not in ("all", name):
            continue
        c, s, p50, p99 = hist(b, a, "etcd_network_peer_round_trip_time_seconds", (("To", to),))
        if c:
            print("  peer RTT to %s  n=+%d largest<=%s" % (name, c, p99))
    other = []
    for m in ("etcd_network_peer_sent_failures_total", "etcd_server_heartbeat_send_failures_total",
              "etcd_server_slow_apply_total", "etcd_server_read_indexes_failed_total",
              "etcd_server_slow_read_indexes_total"):
        d = total(a, m) - total(b, m)
        if d:
            other.append("%s +%d" % (m.replace("etcd_", "").replace("_total", ""), d))
    print("  " + (", ".join(other) if other else "no sent failures, heartbeat failures or slow applies"))
PY
# The summary of two snapshots: sumry BEFORE AFTER [member to show RTT for].
sumry() { python3 -I "$work/sum.py" "$work/m/$1" "$work/m/$2" "${3:-all}" $(etcdctl member list | awk -F', ' '{print $1"="$3}'); }

make_pki() {
  ( cd "$work/pki" || exit 1
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key 2>/dev/null
    openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-08-etcd-ca" -out ca.crt
    for n in p11-08-etcd1 p11-08-etcd2 p11-08-etcd3; do
      openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $n.key 2>/dev/null
      openssl req -new -key $n.key -subj "/CN=$n" -out $n.csr
      openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
        -extfile <(printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' $n) -out $n.crt 2>/dev/null
    done
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out client.key 2>/dev/null
    openssl req -new -key client.key -subj "/CN=p11-08-client" -out client.csr
    openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 \
      -extfile <(printf 'extendedKeyUsage=clientAuth\n') -out client.crt 2>/dev/null )
}

echo '## step 10a: three etcd members with metrics, fsync on'
make_pki # the openssl commands of step 7a: a CA, one certificate per member and a client certificate
run <<'CMD'
docker version --format 'Docker engine {{.Server.Version}}'
uname -r
docker pull --quiet "$IMG" | sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#'
docker run --rm --entrypoint /usr/local/bin/etcd "$IMG" --version | head -1
CMD
run <<'CMD'
for n in 1 2 3; do
  mkdir -p "$work/data/p11-08-etcd$n"
  docker run -d --name p11-08-etcd$n --network "$NET" $HARDEN \
    -v "$work/pki:/pki:ro" -v "$work/data/p11-08-etcd$n:/data" "$IMG" \
    /usr/local/bin/etcd --name p11-08-etcd$n --data-dir /data/etcd \
    --listen-client-urls https://0.0.0.0:2379 --advertise-client-urls https://p11-08-etcd$n:2379 \
    --listen-peer-urls https://0.0.0.0:2380 --initial-advertise-peer-urls https://p11-08-etcd$n:2380 \
    --initial-cluster "$IC" --initial-cluster-state new --initial-cluster-token p11-08-latency \
    --client-cert-auth --trusted-ca-file /pki/ca.crt --cert-file /pki/p11-08-etcd$n.crt --key-file /pki/p11-08-etcd$n.key \
    --peer-client-cert-auth --peer-trusted-ca-file /pki/ca.crt --peer-cert-file /pki/p11-08-etcd$n.crt --peer-key-file /pki/p11-08-etcd$n.key \
    --listen-metrics-urls http://127.0.0.1:2381 --metrics extensive >/dev/null
done
docker ps --filter name=p11-08-etcd --format 'table {{.Names}}\t{{.Status}}'
CMD
wait_ok
L=$(leader_name)
F=; S=
for n in p11-08-etcd1 p11-08-etcd2 p11-08-etcd3; do
  [ "$n" = "$L" ] && continue
  if [ -z "$F" ]; then F=$n; else S=$n; fi
done
export L F S
VIA=$F # the client runs inside a member that is never delayed
if [ -z "$L" ] || [ -z "$F" ] || [ -z "$S" ]; then echo "no leader found: the cluster did not start" >&2; echo '## done'; exit 1; fi
run <<'CMD'
etcdctl member list -w table
roles
echo "leader: $L, follower used for clients: $F, follower to slow down: $S"
CMD
# etcd's peer round-trip histogram is a smoothed value, and the first probe of
# a peer includes the TLS handshake; give the probes time to settle first.
sleep 90

echo '## step 10b: a helper with tc, and whether tc netem works on this kernel'
printf 'FROM %s\nRUN apk add --no-cache %s\n' "$ALPINE" "$TC_PKG" > "$work/Dockerfile"
docker build -q -t "$HELPER" - < "$work/Dockerfile" >/dev/null 2>"$work/build.err"
if [ -z "$(docker images -q "$HELPER")" ]; then
  echo "the helper image did not build, so tc netem was not tried:" >&2; tail -3 "$work/build.err" >&2
  echo '## done'; exit 1
fi
run <<'CMD'
sed -E 's#@sha256:[0-9a-f]{12}[0-9a-f]*#@sha256:...#' "$work/Dockerfile"
docker run --rm --entrypoint tc "$HELPER" -V
# deliberate: without NET_ADMIN the helper is refused
tc_plain $S qdisc add dev eth0 root netem delay 1ms
CMD
run <<'CMD'
etcdctl endpoint health -w table
tcm $S qdisc add dev eth0 root netem delay 100ms
tcm $S -s qdisc show dev eth0
etcdctl endpoint health -w table
CMD
NETEM_OK=0
tcm $S qdisc show dev eth0 2>/dev/null | grep -q netem && NETEM_OK=1
run <<'CMD'
tcm $S qdisc del dev eth0 root
tcm $S qdisc show dev eth0
CMD
if [ "$NETEM_OK" != 1 ]; then
  echo "tc netem does not work on this kernel: the qdisc was refused, so steps 10c to 10f are skipped."
  echo '## done'
  exit 0
fi

echo '## step 10c: the baseline, 35 seconds of metrics'
run <<'CMD'
metrics $F | grep -E '^(etcd_server_has_leader|etcd_server_leader_changes_seen_total|etcd_server_proposals_failed_total|etcd_server_proposals_committed_total) '
metrics $F | grep -E '^etcd_network_peer_round_trip_time_seconds_(sum|count)'
CMD
snap base0
run <<'CMD'
puts 20 $F
sleep 35
CMD
snap base1
run <<'CMD'
sumry base0 base1
CMD

echo "## step 10d: 150 ms on a follower's outgoing traffic"
run <<'CMD'
tcm $S qdisc add dev eth0 root netem delay 150ms
tcm $S qdisc show dev eth0
CMD
snap fol0
run <<'CMD'
puts 20 $F
puts 10 $S
sleep 35
CMD
snap fol1
run <<'CMD'
sumry fol0 fol1 $S
CMD
run <<'CMD'
tcm $S qdisc del dev eth0 root
tcm $S qdisc show dev eth0
CMD

echo "## step 10e: 150 ms on the leader's outgoing traffic"
run <<'CMD'
tcm $L qdisc add dev eth0 root netem delay 150ms
tcm $L qdisc show dev eth0
CMD
snap led0
run <<'CMD'
puts 20 $F
sleep 35
CMD
snap led1
run <<'CMD'
sumry led0 led1 $L
CMD
run <<'CMD'
tcm $L qdisc del dev eth0 root
tcm $L qdisc show dev eth0
CMD

echo '## step 10f: 1500 ms on the leader, longer than the election timeout'
sleep 5
snap big0
run <<'CMD'
etcdctl member list -w table
tcm $L qdisc add dev eth0 root netem delay 1500ms
# deliberate: writes while the leader's messages are 1.5 s late may fail or time out
puts 5 $F 3s
sleep 10
EP=https://$F:2379 roles
tcm $L qdisc del dev eth0 root
sleep 10
CMD
wait_ok
snap big1
run <<'CMD'
sumry big0 big1 $L
roles
CMD

echo '## step 10g: footprint'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --filter name=p11-08 -q)
cat /proc/pressure/memory
CMD

echo '## step 10h: clean up'
run <<'CMD'
docker rm -f p11-08-etcd1 p11-08-etcd2 p11-08-etcd3
docker network rm "$NET"
docker rmi "$HELPER" | head -1
docker ps -a --filter name=p11-08 --format '{{.Names}}' | grep -c . || true
CMD
echo '## done'
