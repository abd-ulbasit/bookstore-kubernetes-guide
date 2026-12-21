#!/usr/bin/env bash
# Lab 03.05, Valkey step: a primary, two replicas and three Sentinels. Tier A.
#
# Run this ONLY against a kind cluster you own. Its output is appended to the
# chapter's transcript as steps 10a to 10h. It creates one namespace,
# p03-05-valkey, labelled restricted, with a StatefulSet of three Valkey nodes
# (emptyDir, no persistence), a StatefulSet of three Sentinels, NetworkPolicies
# and a writer Pod, and it deletes the namespace at the end. It cordons the
# node for 20 seconds in step 10b and uncordons it again. The only thing it
# downloads is the valkey-py wheel, checked against a pinned SHA-256 before it
# is used. Nothing reaches a cloud. The script also runs docker (stats of the
# node container), so it needs a local engine.
set +e

NS=p03-05-valkey
VALKEY='valkey/valkey:9.2.2-alpine@sha256:ae04a5023e8dcdcf6aee74542ca38e1e55769bad888e7b2fb99c232b6a63b21a' # 9.2.2-alpine
PYIMG='python:3.14.11-alpine3.25@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193'   # 3.14.11-alpine3.25
WHEEL=valkey-6.2.0-py3-none-any.whl
WHEEL_URL=https://files.pythonhosted.org/packages/da/10/84312ccb0d328702e27f2e79c18aa84004482dd1737dc58d2b352d7289e2/$WHEEL
WHEEL_SHA=94a12c87cd070e356b2c89e2946fa582d9f65ec2e003ab1867e987220e2beae8

docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
DIR=$(mktemp -d) && cd "$DIR" || exit 1
mkdir files
cleanup() { kubectl uncordon "$NODE" >/dev/null 2>&1; kubectl config set-context --current --namespace=default >/dev/null 2>&1
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1; cd /; rm -rf "$DIR"; }
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# Read a command from stdin, print it as it runs, then run it.
# The names a reader would type (namespace, node, current primary) replace their variables in the display.
# One command per line: each is printed, then run, so output sits under its command.
run() { local cmd line shown v; cmd=$(cat)
  while IFS= read -r line; do shown=$line
    for v in WHEEL_SHA CLUSTER OTHER NODE PRI NS R1 R2 W; do shown=${shown//\$$v/${!v}}; done
    printf '$ %s\n' "$shown"; eval "$line" 2>&1 </dev/null
  done <<<"$cmd"; echo; }
# The Sentinels' view: the short name of the current primary.
primary() { kubectl exec sentinel-0 -- valkey-cli -p 26379 --raw SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster 2>/dev/null | head -n 1 | cut -d. -f1; }
# One primary and two connected replicas, as the nodes themselves report.
settled() { local i r; for i in $(seq 1 60); do
    r=$(for p in valkey-0 valkey-1 valkey-2; do kubectl exec $p -- valkey-cli --raw ROLE 2>/dev/null | tr '\n' ' '; echo; done)
    [ "$(echo "$r" | grep -c '^master ')" = 1 ] && [ "$(echo "$r" | grep -c '^slave .* connected ')" = 2 ] && [ -n "$(primary)" ] && return 0
    sleep 3; done; return 1; }
pod_phase() { kubectl get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
wait_phase() { local i; for i in $(seq 1 ${3:-90}); do [ "$(pod_phase "$1")" = "$2" ] && return 0; sleep 2; done; return 1; }

# The writer Pod: name, seconds to write, key. Same baseline as the nodes.
writer() { cat > writer.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: client}}
spec:
  serviceAccountName: valkey
  automountServiceAccountToken: false
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: writer
      image: $PYIMG
      command: ["python", "/lab/client.py", "$2", "$3"]
      env:
        - {name: NS, value: $NS}
        - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
        - {name: PYTHONPATH, value: /lab/$WHEEL}
        - {name: VALKEY_PASSWORD, valueFrom: {secretKeyRef: {name: valkey-auth, key: password}}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 96Mi}}
      volumeMounts: [{name: lab, mountPath: /lab}, {name: tmp, mountPath: /tmp}]
  volumes:
    - name: lab
      projected: {sources: [{configMap: {name: lab-files}}, {configMap: {name: valkey-py}}]}
    - name: tmp
      emptyDir: {}
YAML
}

echo "## step 10a: a primary, two replicas and three Sentinels under restricted"
# Fail closed: the wheel is used only if its SHA-256 matches the pinned one.
curl -fsSL -o "files/$WHEEL" "$WHEEL_URL" || fail "could not download $WHEEL"
echo "$WHEEL_SHA  files/$WHEEL" | sha256sum -c - >/dev/null 2>&1 || echo "$WHEEL_SHA  files/$WHEEL" | shasum -a 256 -c - >/dev/null 2>&1 || { rm -f "files/$WHEEL"; fail "$WHEEL does not match its pinned SHA-256"; }
export WHEEL_SHA
run <<'CMD'
echo "$WHEEL_SHA  files/valkey-6.2.0-py3-none-any.whl" | sha256sum -c -
CMD

cat > files/valkey.conf <<'EOF'
port 6379
protected-mode no
dir /data
save ""
appendonly no
maxmemory 64mb
# DEBUG SLEEP, from a local connection only, stands in for a replica that stops answering in step 10f.
enable-debug-command local
EOF
cat > files/valkey-start.sh <<'EOF'
# A Pod that comes back follows whoever Sentinel names. With no answer, ordinal 0 is the primary.
set -e
dom=$NS.svc.cluster.local
ord=${HOSTNAME##*-}
me=valkey-$ord.valkey.$dom
umask 077
cp /lab/valkey.conf /data/valkey.conf
{ echo "requirepass $VALKEY_PASSWORD"; echo "masterauth $VALKEY_PASSWORD"; echo "replica-announce-ip $me"; } >> /data/valkey.conf
m=
for s in 0 1 2; do
  m=$(valkey-cli -h sentinel-$s.sentinel.$dom -p 26379 --raw SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster 2>/dev/null | head -n 1) || m=
  [ -n "$m" ] && break
done
[ -z "$m" ] && [ "$ord" != 0 ] && m=valkey-0.valkey.$dom
if [ -n "$m" ] && [ "$m" != "$me" ]; then echo "replicaof $m 6379" >> /data/valkey.conf; fi
echo "starting $me, following: ${m:-nobody (primary)}"
exec valkey-server /data/valkey.conf
EOF
cat > files/sentinel-start.sh <<'EOF'
set -e
dom=$NS.svc.cluster.local
ord=${HOSTNAME##*-}
umask 077
cat > /sentinel/sentinel.conf <<CONF
port 26379
dir /sentinel
sentinel resolve-hostnames yes
sentinel announce-hostnames yes
sentinel announce-ip sentinel-$ord.sentinel.$dom
sentinel monitor mymaster valkey-0.valkey.$dom 6379 2
sentinel auth-pass mymaster $VALKEY_PASSWORD
sentinel down-after-milliseconds mymaster 3000
sentinel failover-timeout mymaster 15000
sentinel parallel-syncs mymaster 1
CONF
exec valkey-sentinel /sentinel/sentinel.conf
EOF
cat > files/client.py <<'EOF'
# A Sentinel-aware writer: appends 1, 2, 3, ... to a list, remembers every number
# the primary acknowledged, and at the end reads the list back from whichever
# node is primary then. An acknowledged number that is missing is a lost write.
import os, sys, time
from valkey.sentinel import Sentinel
secs, key = int(sys.argv[1]), sys.argv[2]
dom = os.environ["NS"] + ".svc.cluster.local"
sent = Sentinel([("sentinel-%d.sentinel.%s" % (i, dom), 26379) for i in range(3)], socket_timeout=0.5)
m = sent.master_for("mymaster", password=os.environ["VALKEY_PASSWORD"], socket_timeout=0.5, socket_connect_timeout=0.5)
t0 = time.time(); print("writer started %s UTC" % time.strftime("%H:%M:%S", time.gmtime(t0)), flush=True); acked = []; errs = {}; node = None; last = 0.0; gap = 0.0; gapat = 0.0; seq = 0
def now(): return time.time() - t0
while now() < secs:
    seq += 1
    try:
        m.rpush(key, seq); acked.append(seq)
        if now() - last > gap: gap, gapat = now() - last, last
        last = now()
        if seq % 20 == 1:
            n = m.config_get("replica-announce-ip")["replica-announce-ip"].split(".")[0]
            if n != node: print("t=%5.1fs acknowledged by %s" % (now(), n), flush=True); node = n
    except Exception as e:
        k = type(e).__name__; w = str(e).split(" ")[0]
        if w.isupper(): k += " " + w
        if k not in errs: print("t=%5.1fs first %s" % (now(), k), flush=True)
        errs[k] = errs.get(k, 0) + 1
    time.sleep(0.01)
time.sleep(6)
for _ in range(20):
    try: stored = set(int(x) for x in m.lrange(key, 0, -1)); break
    except Exception: time.sleep(1)
lost = [x for x in acked if x not in stored]
print("acknowledged %d, refused or failed %d" % (len(acked), sum(errs.values())))
for k, v in sorted(errs.items()): print("  %5d x %s" % (v, k))
print("longest wait between two acknowledgements: %.1fs, from t=%.1fs" % (gap, gapat))
print("acknowledged writes lost: %d%s" % (len(lost), (" (numbers %d to %d)" % (lost[0], lost[-1])) if lost else ""))
EOF

PW=$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24); export PW
cat > policies.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
# Nodes talk to each other only while they carry the label mesh=true.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-mesh, namespace: $NS}
spec:
  podSelector: {matchLabels: {mesh: "true"}}
  policyTypes: [Ingress, Egress]
  ingress: [{from: [{podSelector: {matchLabels: {mesh: "true"}}}], ports: [{port: 6379}, {port: 26379}]}]
  egress: [{to: [{podSelector: {matchLabels: {mesh: "true"}}}], ports: [{port: 6379}, {port: 26379}]}]
---
# The writer reaches every node, mesh label or not.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-writer-in, namespace: $NS}
spec:
  podSelector: {matchExpressions: [{key: app, operator: In, values: [valkey, sentinel]}]}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: client}}}], ports: [{port: 6379}, {port: 26379}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-writer-out, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchExpressions: [{key: app, operator: In, values: [valkey, sentinel]}]}}], ports: [{port: 6379}, {port: 26379}]}]
YAML
node() { # name, port, state directory, extra env line (the Valkey password for the CLI)
cat <<YAML
apiVersion: v1
kind: Service
metadata: {name: $1, namespace: $NS}
spec: {clusterIP: None, publishNotReadyAddresses: true, selector: {app: $1}, ports: [{port: $2}]}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: $1, namespace: $NS}
spec:
  serviceName: $1
  replicas: 3
  podManagementPolicy: Parallel
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1, mesh: "true"}}
    spec:
      serviceAccountName: valkey
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: $1
          image: $VALKEY
          command: ["sh", "/lab/$1-start.sh"]
          env:
            - {name: NS, value: $NS}
            - {name: VALKEY_PASSWORD, valueFrom: {secretKeyRef: {name: valkey-auth, key: password}}}
            $4
          ports: [{containerPort: $2}]
          readinessProbe: {exec: {command: ["sh", "-c", "valkey-cli -p $2 ping | grep -q PONG"]}, periodSeconds: 3}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 48Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: lab, mountPath: /lab}, {name: state, mountPath: $3}, {name: tmp, mountPath: /tmp}]
      volumes:
        - {name: lab, configMap: {name: lab-files}}
        - {name: state, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
YAML
}
{ cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: valkey, namespace: $NS}
automountServiceAccountToken: false
---
# The stale Service: the "primary" Service points at ordinal 0, a habit, not a fact.
apiVersion: v1
kind: Service
metadata: {name: valkey-primary, namespace: $NS}
spec: {selector: {statefulset.kubernetes.io/pod-name: valkey-0}, ports: [{port: 6379}]}
---
YAML
node valkey 6379 /data '- {name: VALKEYCLI_AUTH, valueFrom: {secretKeyRef: {name: valkey-auth, key: password}}}'; echo '---'; node sentinel 26379 /sentinel ''; } > nodes.yaml

run <<'CMD'
kubectl create namespace $NS
kubectl label namespace $NS pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl config set-context --current --namespace=$NS
kubectl create secret generic valkey-auth --from-literal=password="$PW"
kubectl create configmap lab-files --from-file=files/valkey.conf --from-file=files/valkey-start.sh --from-file=files/sentinel-start.sh --from-file=files/client.py
kubectl create configmap valkey-py --from-file=files/valkey-6.2.0-py3-none-any.whl
kubectl apply -f policies.yaml -f nodes.yaml
CMD
run <<'CMD'
kubectl rollout status statefulset/valkey --timeout=240s
kubectl rollout status statefulset/sentinel --timeout=240s
CMD
settled || fail "the Valkey nodes did not settle as one primary and two replicas"
for i in $(seq 1 40); do
  [ "$(kubectl exec sentinel-0 -- valkey-cli -p 26379 --raw SENTINEL CKQUORUM mymaster 2>/dev/null | cut -c1-2)" = OK ] && break; sleep 3; done
run <<'CMD'
kubectl get pods
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL GET-PRIMARY-ADDR-BY-NAME mymaster
kubectl exec valkey-0 -- valkey-cli INFO replication | grep -E '^(role|connected_slaves|slave[0-9])'
kubectl exec sentinel-0 -- valkey-cli -p 26379 SENTINEL CKQUORUM mymaster
kubectl exec valkey-0 -- valkey-cli CONFIG GET min-replicas-to-write
CMD

echo "## step 10b: the writer keeps writing and its primary is force-deleted (the kubelet sends SIGTERM)"
writer writer-kill 45 kill
run <<'CMD'
kubectl apply -f writer.yaml
CMD
wait_phase writer-kill Running || fail "the writer did not start"
sleep 8
PRI=$(primary); export PRI
run <<'CMD'
echo "the primary is $PRI"
date -u '+%H:%M:%S UTC, the forced delete'
kubectl cordon $NODE
kubectl delete pod $PRI --force --grace-period=0
CMD
sleep 20
run <<'CMD'
kubectl uncordon $NODE
CMD
wait_phase writer-kill Succeeded 60 || fail "the writer did not finish"
settled || fail "the nodes did not settle after the kill"
run <<'CMD'
kubectl logs writer-kill
CMD
run <<'CMD'
kubectl logs sentinel-0 | grep -E '\+(sdown master|odown|switch-master)' | tail -n 3
for p in valkey-0 valkey-1 valkey-2; do echo "$p: $(kubectl exec $p -- valkey-cli --raw ROLE | head -n 1)"; done
CMD

echo "## step 10c: a Service that still points at ordinal 0, and a client that asks Sentinel"
run <<'CMD'
echo "the primary is now $(primary); the Service valkey-primary selects:"
kubectl get endpointslice -l kubernetes.io/service-name=valkey-primary -o jsonpath='{.items[*].endpoints[*].targetRef.name}{"\n"}'
CMD
echo "# deliberate: the write through the Service reaches a replica and is refused"
run <<'CMD'
kubectl exec valkey-1 -- valkey-cli -h valkey-primary SET stale 1
CMD
writer writer-ask 3 ask
run <<'CMD'
kubectl apply -f writer.yaml
CMD
wait_phase writer-ask Succeeded 60 || fail "the second writer did not finish"
run <<'CMD'
kubectl logs writer-ask
CMD

# One partition drill: cut the current primary off from the replicas and the
# Sentinels, keep it reachable for the writer, heal 25 seconds later.
drill() { # name
  W=$1; export W
  writer "$W" 50 "$W"
  run <<'CMD'
kubectl apply -f writer.yaml
CMD
  wait_phase "$W" Running || fail "the writer did not start"
  sleep 8
  PRI=$(primary); export PRI
  run <<'CMD'
echo "the primary is $PRI"
kubectl label pod $PRI mesh-
CMD
  sleep 3
  # NetworkPolicy changes need not close connections that are already open
  # (the Kubernetes docs say it is implementation defined). Look, then close them.
  run <<'CMD'
kubectl exec $PRI -- valkey-cli INFO replication | grep -E '^(connected_slaves|slave[0-9])'
kubectl exec $PRI -- valkey-cli CLIENT KILL TYPE replica
kubectl exec $PRI -- valkey-cli CLIENT KILL TYPE pubsub
kubectl exec $PRI -- valkey-cli CLIENT KILL TYPE normal SKIPME yes
CMD
  sleep 2
  echo "# deliberate: from another node the cut-off primary no longer answers"
  OTHER=valkey-0; [ "$PRI" = valkey-0 ] && OTHER=valkey-1; export OTHER
  run <<'CMD'
kubectl exec $OTHER -- timeout 3 valkey-cli -h $PRI.valkey.$NS.svc.cluster.local ping; echo "exit status $?"
CMD
  sleep 12
  run <<'CMD'
echo "the Sentinels now say the primary is $(primary)"
kubectl label pod $PRI mesh=true
CMD
  wait_phase "$W" Succeeded 60 || fail "the writer did not finish"
  settled || fail "the nodes did not settle after the heal"
  run <<'CMD'
kubectl logs $W
CMD
  run <<'CMD'
kubectl logs sentinel-0 | grep -E '\+(sdown master|odown|switch-master)' | tail -n 3
for p in valkey-0 valkey-1 valkey-2; do echo "$p: $(kubectl exec $p -- valkey-cli --raw ROLE | head -n 1)"; done
CMD
}

echo "## step 10d: a partition with the default min-replicas-to-write of 0: acknowledged writes lost"
drill open

echo "## step 10e: the same partition with min-replicas-to-write 1 and min-replicas-max-lag 2"
run <<'CMD'
for p in valkey-0 valkey-1 valkey-2; do kubectl exec $p -- valkey-cli CONFIG SET min-replicas-to-write 1 min-replicas-max-lag 2; done
kubectl exec valkey-0 -- valkey-cli CONFIG GET min-replicas-*
CMD
drill bounded

echo "## step 10f: replicas that stop answering while the link stays open: min-replicas-max-lag at work"
writer lag 20 lag
run <<'CMD'
kubectl apply -f writer.yaml
CMD
wait_phase lag Running || fail "the writer did not start"
sleep 4
PRI=$(primary); R=$(for p in valkey-0 valkey-1 valkey-2; do [ $p != $PRI ] && echo $p; done); R1=$(echo $R | cut -d' ' -f1); R2=$(echo $R | cut -d' ' -f2); export PRI R1 R2
run <<'CMD'
echo "the primary is $PRI; its replicas are $R1 and $R2"
date -u '+%H:%M:%S UTC, both replicas sleep for 8 seconds'
kubectl exec $R1 -- valkey-cli DEBUG SLEEP 8 &
kubectl exec $R2 -- valkey-cli DEBUG SLEEP 8 &
wait
CMD
wait_phase lag Succeeded 60 || fail "the writer did not finish"
settled || fail "the nodes did not settle after the sleep"
run <<'CMD'
kubectl logs lag
CMD

echo "## step 10g: footprint"
for p in valkey-0 valkey-1 valkey-2 sentinel-0 sentinel-1 sentinel-2; do
  kubectl exec $p -- cat /sys/fs/cgroup/memory.current 2>/dev/null; done | awk '{s+=$1} END {printf "%d\n", s/1048576}' > mem.txt
CLUSTER=${ctx#kind-}; export CLUSTER
run <<'CMD'
echo "the six Valkey and Sentinel Pods hold $(cat mem.txt) MiB (memory.current, summed)"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.MemPerc}}' $CLUSTER-control-plane | sed "s/^$CLUSTER-//"
docker exec $CLUSTER-control-plane cat /proc/pressure/memory
CMD

echo "## step 10h: tear down what the lab created"
run <<'CMD'
kubectl delete namespace $NS --wait=true
kubectl config set-context --current --namespace=default
kubectl get nodes -o jsonpath='{.items[*].spec.unschedulable}{"\n"}'
CMD
echo "## done"
