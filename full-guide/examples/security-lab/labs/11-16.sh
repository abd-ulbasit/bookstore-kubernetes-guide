#!/usr/bin/env bash
# Chapter 11.16: partitions, pauses and fencing, tested on kind. Tier A (kind).
#
# A three-member etcd runs as a StatefulSet in p11-16-etcd (the etcd image the
# kind node ships, registry.k8s.io/etcd:3.7.0-0, pinned by digest, mutual TLS).
# A small Go client (examples/partition-lab, built in a pinned golang container
# and loaded into kind) records every put, get and compare-and-swap with its
# start, end and result. Porcupine checks that history for linearizability.
#
#   step 3  a clean history, which the checker accepts
#   step 4  does a NetworkPolicy cut an established flow? A new connection is
#           refused, but the members' open peer connections are checked too
#   step 5  Chaos Mesh (chart 2.8.7, pinned and checked) cuts one member off from
#           the other two. The namespace-scoped install that 11.07 used never
#           reconciles the NetworkChaos here (deliberate step), so the lab
#           installs the controller in cluster scope and lets it inject only into
#           namespaces annotated chaos-mesh.org/inject=enabled. Then the
#           linearizable read on the cut member fails, the serializable read
#           returns a stale value, and the checker flags the history that used it
#           (and passes it again without those reads).
#   step 6  two replicas of an elector on client-go leader election: the holder
#           is stopped with kill -STOP from the kind node for longer than its
#           lease, the other replica takes over, the first resumes and writes
#           once more. Without fencing the stale write lands in the store; with a
#           fencing token (the Lease's leaseTransitions) it is refused.
#   step 7  footprint: the node container's memory peak and memory pressure
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-. Nothing reaches a cloud. It creates namespaces p11-16-etcd and
# p11-16-apps (restricted) and p11-16-chaos (privileged: the Chaos Mesh daemon
# needs hostPID, hostPath and a privileged container; the namespace keeps audit
# and warn at restricted and is in security/namespace-exceptions.yaml), the
# Chaos Mesh cluster-scoped objects and CRDs, one image
# p11-16-tools:lab, and a Pod named probe, and removes all of them on exit. It
# refuses to run if that image already exists, and if Chaos Mesh is already
# installed in the cluster (its CRDs or a release named chaos-mesh), because
# it deletes the CRDs it installed and would delete someone else's. The etcd
# members share one certificate and the clients share another, both made here
# and gone with the lab; a real cluster issues one per member (11.12). The elector's Pods keep
# their ServiceAccount token because they call the API. The cluster's own etcd
# is unaffected. The harness's kind cluster has unsafe-no-fsync on its etcd (the
# cluster is disposable; never set that on one whose data you need).
#
# Needs docker, kind, kubectl, helm, jq, curl and openssl on a Linux host (step
# 7 reads /proc/pressure/memory). The Go modules are checked by go.sum in the
# image build. The chart is checked against the repository's published digest
# and a pinned one. Steps that fail on purpose are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*" >&2; exit 1; }

ETCD_IMG='registry.k8s.io/etcd:3.7.0-0@sha256:6ecefbe2510c4a30573a62a4d6dd175acf881ca67003fcd91849a16df7a724d5'
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # busybox:1.36
TOOLS=p11-16-tools:lab
CM_CHART=2.8.7 CM_SHA=c963e0f4ed2e30c1c7e236477f1c31fcf988b171991801bbe392546948436d38
CM_CTRL='v2.8.7@sha256:b617afa786a654eb6ba3a947a40d9e20db2bae8f17ded71947d5744dceea2ae4'
CM_DAEMON='v2.8.7@sha256:87d5d2091bc134b857dba1e391b4bd3148a670e05243fe75b2e944cda166a92e'
E=p11-16-etcd A=p11-16-apps C=p11-16-chaos
SVC=etcd.$E.svc

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/partition-lab"
[ -f "$SRC/go.sum" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kind kubectl helm jq curl openssl; do command -v $t >/dev/null 2>&1 || { echo "missing tool: $t" >&2; exit 2; }; done
case "$(kubectl config current-context 2>/dev/null)" in
  kind-*) CL=$(kubectl config current-context); CL=${CL#kind-} ;;
  *) echo "refusing to run: the kubectl context is not a kind cluster" >&2; exit 2 ;;
esac
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker inspect "$NODE" >/dev/null 2>&1 || { echo "the node $NODE is not a container on this Docker engine" >&2; exit 2; }
docker image inspect "$TOOLS" >/dev/null 2>&1 && { echo "refusing to run: the image $TOOLS exists here and this script removes it on exit" >&2; exit 2; }

# Chaos Mesh CRDs are cluster-wide: never install over, or delete, someone else's.
if kubectl get crd -o name 2>/dev/null | grep -q 'chaos-mesh\.org' || helm list -A -q 2>/dev/null | grep -qx chaos-mesh; then
  echo "refusing to run: Chaos Mesh is already installed here" >&2; exit 2
fi
work=$(mktemp -d) && cd "$work" || exit 1
SAMPLER=
CM_OURS=   # set to 1 just before this lab's own helm install; only then are the CRDs deleted
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  kubectl -n $E delete networkchaos --all --ignore-not-found --wait=false >/dev/null 2>&1
  helm -n $C uninstall chaos-mesh >/dev/null 2>&1
  [ -n "$CM_OURS" ] && kubectl delete $(kubectl get crd -o name 2>/dev/null | grep chaos-mesh.org) --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete ns $E $A $C --ignore-not-found --wait=false >/dev/null 2>&1
  docker rmi "$TOOLS" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# etcdctl inside a member's container: ec POD ARGS. It talks to that member only.
# etcdctl's own JSON log lines on stderr are dropped; its error line stays.
ec() { local p=$1 out rc; shift; out=$(kubectl -n $E exec "$p" -c etcd -- etcdctl "$@" 2>&1); rc=$?; [ -n "$out" ] && printf '%s\n' "$out" | grep -v '^{"level"'; return $rc; }
# One line per member: does it know a leader, is it the leader, what term.
st() { ec "$1" endpoint status -w json | jq -r '.[0] | "'"$1"': hasLeader=\(.Status.leader != 0) isLeader=\(.Status.leader == .Status.header.member_id) raftTerm=\(.Status.raftTerm)"'; }
yaml_apply() { kubectl apply -f "$1" 2>&1 | sed 's/ \(created\|configured\|unchanged\)$/ \1/'; }

echo '## step 0: the lab cluster, the tools and the etcd image the node already holds'
run <<'CMD'
kubectl config current-context; kubectl version --client | head -1; kind version; helm version --short; docker version --format 'docker {{.Server.Version}}'
CMD
run <<'CMD'
kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
docker exec $NODE crictl images | grep -E '^(IMAGE|registry.k8s.io/etcd )'
CMD
# Memory sampler for the footprint in step 7: the node container, every 5 seconds.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{print $1}' >> "$work/mem.txt"; sleep 5; done ) &
SAMPLER=$!

echo '## step 1: build the client, the checker and the elector in a pinned golang container; load the image'
run <<'CMD'
docker build -q -t $TOOLS "$SRC" >/dev/null && docker images $TOOLS --format '{{.Repository}}:{{.Tag}} {{.Size}}'
kind load docker-image $TOOLS --name $CL >/dev/null 2>&1; docker exec $NODE crictl images | grep -E '^(IMAGE|docker.io/library/p11-16-tools) '
CMD
docker image inspect "$TOOLS" >/dev/null 2>&1 || fail "the tools image did not build"

echo '## step 2: three etcd members with mutual TLS, in a restricted namespace behind default-deny policies'
mkdir pki && cd pki
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out ca.key 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 2 -subj "/CN=p11-16-ca" -out ca.crt
for n in member client; do openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $n.key 2>/dev/null; openssl req -new -key $n.key -subj "/CN=p11-16-$n" -out $n.csr; done
openssl x509 -req -in member.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -out member.crt 2>/dev/null \
  -extfile <(printf 'subjectAltName=DNS:*.%s,DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' $SVC $SVC)
openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -out client.crt 2>/dev/null -extfile <(printf 'extendedKeyUsage=clientAuth\n')
cd ..
cat > ns.yaml <<YAML
$(for n in $E $A; do printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    pod-security.kubernetes.io/enforce: restricted\n    pod-security.kubernetes.io/audit: restricted\n    pod-security.kubernetes.io/warn: restricted\n---\n' $n; done)
YAML
# Policies: default deny both ways; DNS out; etcd peers talk on 2380 only to Pods
# labelled etcd-peer=true; clients reach 2379 only from labelled Pods of p11-16-apps.
cat > netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $E}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $E}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-peers, namespace: $E}
spec:
  podSelector: {matchLabels: {etcd-peer: "true"}}
  policyTypes: [Ingress, Egress]
  ingress: [{from: [{podSelector: {matchLabels: {etcd-peer: "true"}}}], ports: [{protocol: TCP, port: 2380}]}]
  egress: [{to: [{podSelector: {matchLabels: {etcd-peer: "true"}}}], ports: [{protocol: TCP, port: 2380}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-clients, namespace: $E}
spec:
  podSelector: {matchLabels: {app: etcd}}
  policyTypes: [Ingress]
  ingress: [{from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $A}}, podSelector: {matchLabels: {etcd-client: "true"}}}], ports: [{protocol: TCP, port: 2379}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $A}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns, namespace: $A}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-etcd, namespace: $A}
spec:
  podSelector: {matchLabels: {etcd-client: "true"}}
  policyTypes: [Egress]
  egress: [{to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $E}}, podSelector: {matchLabels: {app: etcd}}}], ports: [{protocol: TCP, port: 2379}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-apiserver, namespace: $A}
spec:
  podSelector: {matchLabels: {role: elector}}
  policyTypes: [Egress]
  # The API server is on the node's address, which differs per cluster, and the
  # Service address reaches it on 443; those two ports to any address are the
  # narrowest portable rule here. In production, name the range.
  egress: [{to: [{ipBlock: {cidr: 0.0.0.0/0}}], ports: [{protocol: TCP, port: 6443}, {protocol: TCP, port: 443}]}]
YAML
PEERS=$(for i in 0 1 2; do printf 'etcd-%s=https://etcd-%s.%s:2380,' $i $i $SVC; done); PEERS=${PEERS%,}
cat > etcd.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: etcd, namespace: $E}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: etcd, namespace: $E}
spec:
  clusterIP: None
  publishNotReadyAddresses: true
  selector: {app: etcd}
  ports: [{name: client, port: 2379}, {name: peer, port: 2380}]
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: etcd, namespace: $E}
spec:
  serviceName: etcd
  replicas: 3
  podManagementPolicy: Parallel
  selector: {matchLabels: {app: etcd}}
  template:
    metadata:
      labels: {app: etcd, etcd-peer: "true"}
    spec:
      serviceAccountName: etcd
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: etcd
          image: $ETCD_IMG # 3.7.0-0
          command: [/usr/local/bin/etcd]
          args:
            - --name=\$(POD_NAME)
            - --data-dir=/var/lib/etcd/data
            - --listen-client-urls=https://0.0.0.0:2379
            - --advertise-client-urls=https://\$(POD_NAME).$SVC:2379
            - --listen-peer-urls=https://0.0.0.0:2380
            - --initial-advertise-peer-urls=https://\$(POD_NAME).$SVC:2380
            - --initial-cluster=$PEERS
            - --initial-cluster-token=p11-16
            - --client-cert-auth
            - --trusted-ca-file=/pki/ca.crt
            - --cert-file=/pki/tls.crt
            - --key-file=/pki/tls.key
            - --peer-client-cert-auth
            - --peer-trusted-ca-file=/pki/ca.crt
            - --peer-cert-file=/pki/tls.crt
            - --peer-key-file=/pki/tls.key
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: ETCDCTL_ENDPOINTS, value: "https://127.0.0.1:2379"}
            - {name: ETCDCTL_CACERT, value: /pki/ca.crt}
            - {name: ETCDCTL_CERT, value: /pki/tls.crt}
            - {name: ETCDCTL_KEY, value: /pki/tls.key}
          ports: [{name: client, containerPort: 2379}, {name: peer, containerPort: 2380}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: data, mountPath: /var/lib/etcd}
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: etcd-pki, defaultMode: 0440}}
YAML
run <<'CMD'
yaml_apply ns.yaml
kubectl -n $E create secret generic etcd-pki --from-file=ca.crt=pki/ca.crt --from-file=tls.crt=pki/member.crt --from-file=tls.key=pki/member.key
kubectl -n $A create secret generic client-pki --from-file=ca.crt=pki/ca.crt --from-file=tls.crt=pki/client.crt --from-file=tls.key=pki/client.key
yaml_apply netpol.yaml
yaml_apply etcd.yaml
kubectl -n $E rollout status statefulset/etcd --timeout=240s
CMD
ok=0; for i in $(seq 1 60); do n=0; for p in etcd-0 etcd-1 etcd-2; do ec $p endpoint health >/dev/null 2>&1 && n=$((n+1)); done; [ $n = 3 ] && { ok=1; break; }; sleep 2; done
[ "$ok" = 1 ] || fail "the three etcd members did not become healthy"
run <<'CMD'
ec etcd-0 member list -w json | jq -r '.members[] | "\(.name) learner=\(.isLearner // false) \(.clientURLs[0])"'
for p in etcd-0 etcd-1 etcd-2; do st $p; done
CMD
# The minority will be a follower, so the majority keeps its leader and the drill is only about the cut.
MIN=; for p in etcd-0 etcd-1 etcd-2; do [ -z "$MIN" ] && st $p | grep -q 'isLeader=false' && MIN=$p; done
MAJ=$(for p in etcd-0 etcd-1 etcd-2; do [ "$p" != "$MIN" ] && echo $p; done)
MAJ1=$(echo $MAJ | cut -d' ' -f1); MAJ2=$(echo $MAJ | cut -d' ' -f2)
epurl() { printf 'https://%s.%s:2379' "$1" "$SVC"; }
WEPS=$(epurl $MAJ1),$(epurl $MAJ2); ALLEPS=$(epurl etcd-0),$(epurl etcd-1),$(epurl etcd-2)
echo "# the minority in this lab will be $MIN, a follower; the majority is $MAJ1 and $MAJ2"
echo

# hist_job NAME ARGS...: one Job of the client, with the section 1 baseline.
hist_job() {
  local name=$1; shift
  { cat <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: $name, namespace: $A}
spec:
  backoffLimit: 0
  template:
    metadata:
      labels: {app: hist, etcd-client: "true"}
    spec:
      restartPolicy: Never
      serviceAccountName: hist
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: hist
          image: $TOOLS
          imagePullPolicy: Never
          command: [/hist]
          args:
YAML
    for a in "$@"; do printf '            - "%s"\n' "$a"; done
    cat <<YAML
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: client-pki, defaultMode: 0440}}
YAML
  } > "$name.yaml"
  kubectl apply -f "$name.yaml" >/dev/null && kubectl -n $A wait --for=condition=complete job/$name --timeout=180s >/dev/null 2>&1
  kubectl -n $A logs job/$name > "$name.jsonl"
  [ -s "$name.jsonl" ] || fail "the Job $name wrote no history"
}
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: hist, namespace: $A}
automountServiceAccountToken: false
YAML

echo '## step 3: a clean history, every client on every member, and the checker'
hist_job clean -write-endpoints=$ALLEPS -read-endpoints=$ALLEPS -writers=3 -readers=2 -read-consistency=l -seed -d=8s
run <<'CMD'
wc -l < clean.jsonl; head -3 clean.jsonl
CMD
run <<'CMD'
cat clean.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker; echo exit=$?
CMD

echo '## step 4: does a NetworkPolicy cut an established flow?'
cat > probe.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe, namespace: $E, labels: {app: probe}}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $BUSYBOX # busybox:1.36
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
YAML
kubectl apply -f probe.yaml >/dev/null && kubectl -n $E wait --for=condition=Ready pod/probe --timeout=120s >/dev/null 2>&1
echo '## step 4a (deliberate): a new connection to etcd-0:2380 from a Pod outside the peer policy is refused'
run <<'CMD'
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
kubectl -n $E label pod probe etcd-peer=true >/dev/null && sleep 2
kubectl -n $E exec probe -- sh -c "nc -z -w 3 etcd-0.$SVC 2380; echo exit=\$?"
CMD
echo "## step 4b: take the label off $MIN; the policy now denies its peer traffic, but its peer connections were opened before"
run <<'CMD'
ec $MAJ1 put /p11-16/probe v1
kubectl -n $E label pod $MIN etcd-peer-
CMD
# Poll for up to 45 s for the linearizable read on the member to fail, which it does once it loses the leader.
cut=0; for i in $(seq 1 15); do sleep 3; ec $MIN get /p11-16/probe --command-timeout=2s >/dev/null 2>&1 || { cut=1; break; }; done
run <<'CMD'
kubectl -n $E exec probe -- sh -c "nc -z -w 3 $MIN.$SVC 2380; echo exit=\$?"
st $MIN
ec $MIN get /p11-16/probe --print-value-only --command-timeout=5s
CMD
if [ "$cut" = 0 ]; then METHOD=chaos
  echo "# verdict: after 45 s the linearizable read on $MIN still works, so kindnet did not cut the established peer connections; the partition needs Chaos Mesh"
else METHOD=netpol; echo "# verdict: kindnet cut the established connections after about $((i*3)) s; the partition is the label"; fi
echo
kubectl -n $E label pod $MIN etcd-peer=true --overwrite >/dev/null
kubectl -n $E delete pod probe --wait=false >/dev/null 2>&1

if [ "$METHOD" = chaos ]; then
# cm_values scoped|cluster writes the chart values.
cm_values() {
  { if [ "$1" = scoped ]; then printf 'clusterScoped: false\ncontrollerManager:\n  targetNamespace: %s\n  replicaCount: 1\n' $E
    else printf 'clusterScoped: true\ncontrollerManager:\n  enableFilterNamespace: true\n  replicaCount: 1\n'; fi
  cat <<YAML
  image: {tag: "$CM_CTRL"}
  securityContext: {seccompProfile: {type: RuntimeDefault}}
chaosDaemon:
  image: {tag: "$CM_DAEMON"}
  runtime: containerd
  socketPath: /run/containerd/containerd.sock
  privileged: true
dashboard: {create: false}
dnsServer: {create: false}
enableProfiling: false
YAML
  } > chaos-values.yaml
}
# cm_log_counts N: count what the controller's log says about starting up, polling up to N
# times 2 s for the first networkchaos-pipeline worker (it starts after leader election).
cm_log_counts() {
  local n=0 i log
  for i in $(seq 1 $1); do
    log=$(kubectl -n $C logs deploy/chaos-controller-manager 2>&1)
    n=$(printf '%s\n' "$log" | grep -c 'Starting workers.*networkchaos-pipeline')
    [ "$n" -gt 0 ] && break; sleep 2
  done
  echo "controller log: $(printf '%s\n' "$log" | grep -c 'Starting EventSource') EventSource lines, $(printf '%s\n' "$log" | grep -c 'Starting workers') workers lines, $n for networkchaos-pipeline"
}
# chart_fetch REPO_URL CHART VERSION PINNED_SHA256: the packaged chart must match the digest the repository
# index publishes and the pinned one; on a mismatch the file is removed and nothing is installed.
chart_fetch() {
  local f="$2-$3.tgz" pub
  rm -f "$f"
  if helm pull "$2" --repo "$1" --version "$3" >/dev/null 2>&1 && curl -fsSL -o "$2-index.yaml" "${1%/}/index.yaml" &&
    pub=$(awk -v n="$2" -v v="$3" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm==n {print d}' "$2-index.yaml") &&
    echo "$pub  $f" | sha256sum -c - >/dev/null 2>&1 && echo "$4  $f" | sha256sum -c - >/dev/null 2>&1; then
    echo "$f: sha256 ${4:0:16}... matches the repository index and the pin"; return 0
  fi
  rm -f "$f"; echo "chart_fetch: $f did not pass its digest checks; removed, not installing" >&2; return 1
}
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: p11-16-chaos
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
chart_fetch https://charts.chaos-mesh.org chaos-mesh $CM_CHART $CM_SHA || fail "the Chaos Mesh chart did not pass its checks"
[ -f chaos-mesh-$CM_CHART.tgz ] || fail "the chart is not there"
cat > partition.yaml <<YAML
apiVersion: chaos-mesh.org/v1alpha1
kind: NetworkChaos
metadata: {name: cut-$MIN, namespace: $E}
spec:
  action: partition
  mode: all
  selector:
    pods: {$E: [$MIN]}
  direction: both
  target:
    mode: all
    selector:
      pods: {$E: [$MAJ1, $MAJ2]}
YAML
echo "## step 5a: Chaos Mesh $CM_CHART in its own privileged namespace; first the namespace-scoped install that 11.07 used"
cm_values scoped
CM_OURS=1
helm install chaos-mesh chaos-mesh-$CM_CHART.tgz -n $C -f chaos-values.yaml --wait --timeout 5m >/dev/null 2>&1
kubectl apply -f partition.yaml >/dev/null; sleep 25
echo '## step 5a (deliberate): in that mode the NetworkChaos is never reconciled, so nothing is cut'
run <<'CMD'
kubectl -n $E get networkchaos cut-$MIN -o jsonpath='{.status}{"\n"}'
cm_log_counts 5
CMD
kubectl delete -f partition.yaml >/dev/null 2>&1; helm -n $C uninstall chaos-mesh --wait >/dev/null 2>&1; kubectl -n $C wait --for=delete pod --all --timeout=120s >/dev/null 2>&1
echo '## step 5a, again: the controller in cluster scope, injecting only into namespaces annotated chaos-mesh.org/inject=enabled'
cm_values cluster
run <<'CMD'
helm install chaos-mesh chaos-mesh-$CM_CHART.tgz -n $C -f chaos-values.yaml --wait --timeout 5m | head -3
kubectl annotate namespace $E chaos-mesh.org/inject=enabled
kubectl -n $C get pods -o custom-columns=POD:.metadata.generateName,READY:.status.containerStatuses[0].ready,PRIVILEGED:.spec.containers[0].securityContext.privileged
kubectl get clusterrolebinding -o name | grep chaos-mesh-chaos-controller-manager
cm_log_counts 30
CMD
fi
isolate() { if [ "$METHOD" = chaos ]; then kubectl apply -f partition.yaml; else kubectl -n $E label pod $MIN etcd-peer-; fi; }
heal() { if [ "$METHOD" = chaos ]; then kubectl delete -f partition.yaml; else kubectl -n $E label pod $MIN etcd-peer=true --overwrite; fi; }

echo "## step 5b: cut $MIN off from the other two members (the health check on $MIN fails: deliberate)"
run <<'CMD'
ec $MAJ1 put /p11-16/probe before
isolate
CMD
inject_wait() { local i; for i in $(seq 1 25); do ec $MIN get /p11-16/probe --command-timeout=2s >/dev/null 2>&1 && sleep 1 || return 0; done; return 1; }
if [ "$METHOD" = chaos ]; then inject_wait || echo "# the cut did not take effect"; fi
run <<'CMD'
st $MIN; st $MAJ1
ec $MIN endpoint health --command-timeout=3s
ec $MAJ1 endpoint health --command-timeout=3s
CMD
echo "## step 5c: a write goes to the majority; on $MIN the linearizable read fails (deliberate) and the serializable read is stale"
run <<'CMD'
ec $MAJ1 put /p11-16/probe after
ec $MAJ1 get /p11-16/probe --print-value-only
CMD
run <<'CMD'
ec $MIN get /p11-16/probe --print-value-only --command-timeout=5s
CMD
run <<'CMD'
ec $MIN get /p11-16/probe --print-value-only --consistency=s
CMD
echo "## step 5d: the same cut while the client records a history: writers on the majority, one linearizable and one serializable reader on $MIN"
hist_job cut -write-endpoints=$WEPS -read-endpoints=$(epurl $MIN) -writers=3 -readers=2 -read-consistency=l,s -op-timeout=2s -d=10s
run <<'CMD'
jq -sc '[.[] | select(.kind == "get")] | group_by(.group) | map({group: .[0].group, reads: length, failed: map(select(.err != null)) | length})[]' cut.jsonl
jq -nc 'first(inputs | select(.group == "reader-l" and .err != null) | {group, key, err})' cut.jsonl
jq -nc 'first(inputs | select(.group == "reader-s") | {group, key, out})' cut.jsonl
CMD
echo '## step 5e (deliberate): the checker on the clean history and the cut one together'
run <<'CMD'
cat clean.jsonl cut.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker; echo exit=$?
CMD
echo '## step 5f: the same history without the serializable reads'
run <<'CMD'
cat clean.jsonl cut.jsonl | docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 $TOOLS /checker -skip-mode=s; echo exit=$?
CMD
echo "## step 5g: heal; $MIN catches up"
run <<'CMD'
heal
CMD
for i in $(seq 1 40); do [ "$(ec $MIN get /p11-16/probe --print-value-only --consistency=s 2>/dev/null)" = after ] && break; sleep 1; done
run <<'CMD'
st $MIN
ec $MIN get /p11-16/probe --print-value-only --consistency=s
ec $MIN get /p11-16/probe --print-value-only
CMD

echo '## step 6: a paused leader'
cat > elector.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: elector, namespace: $A}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: elector-lease, namespace: $A}
rules: [{apiGroups: [coordination.k8s.io], resources: [leases], verbs: [get, create, update]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: elector-lease, namespace: $A}
subjects: [{kind: ServiceAccount, name: elector, namespace: $A}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: elector-lease}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: elector, namespace: $A}
spec:
  replicas: 2
  selector: {matchLabels: {app: elector}}
  template:
    metadata:
      labels: {app: elector, role: elector, etcd-client: "true"}
    spec:
      serviceAccountName: elector
      automountServiceAccountToken: true # a dedicated ServiceAccount; the elector calls the API
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: elector
          image: $TOOLS
          imagePullPolicy: Never
          command: [/elector]
          args: ["-namespace=$A", "-endpoints=$ALLEPS", "-fencing=FENCING"]
          env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: pki, mountPath: /pki, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pki, secret: {secretName: client-pki, defaultMode: 0440}}
YAML
holder() { kubectl -n $A get lease p11-16-elector -o jsonpath='{.spec.holderIdentity}' 2>/dev/null; }
lease_line() { kubectl -n $A get lease p11-16-elector -o jsonpath='holder={.spec.holderIdentity} leaseDurationSeconds={.spec.leaseDurationSeconds} leaseTransitions={.spec.leaseTransitions}{"\n"}' | sed -E 's/elector-[a-z0-9]+-/elector-/g'; }
# short_logs: both Pods' lines in time order, the ReplicaSet hash dropped from the names.
short_logs() { for p in $(kubectl -n $A get pods -l app=elector -o name); do kubectl -n $A logs $p; done | grep -E "$1" | sort | sed -E 's/elector-[a-z0-9]+-/elector-/g'; }

pause_drill() {
  local fencing=$1 H cid pid i
  sed "s/FENCING/$fencing/" elector.yaml | kubectl apply -f - >/dev/null
  kubectl -n $A rollout status deploy/elector --timeout=180s >/dev/null 2>&1
  for i in $(seq 1 60); do H=$(holder); [ -n "$H" ] && break; sleep 1; done
  sleep 8
  H=$(holder)
  # Stop the holder between its leadership check and its write: wait for the "preparing" line.
  for i in $(seq 1 100); do kubectl -n $A logs "$H" --tail=1 2>/dev/null | grep -q preparing && break; sleep 0.3; done
  cid=$(kubectl -n $A get pod "$H" -o jsonpath='{.status.containerStatuses[0].containerID}'); cid=${cid#containerd://}
  pid=$(docker exec "$NODE" crictl inspect --output go-template --template '{{.info.pid}}' "$cid")
  echo "# the holder is ${H//elector-*-/elector-}; its process is PID $pid on the node"
  run <<'CMD'
lease_line
docker exec $NODE kill -STOP $pid
docker exec $NODE sh -c "grep State /proc/$pid/status"
sleep 24
lease_line
CMD
  run <<'CMD'
docker exec $NODE kill -CONT $pid
sleep 14
CMD
  run <<'CMD'
short_logs 'started|claimed|stored|REFUSED|stopped|could not'
CMD
  run <<'CMD'
ec etcd-0 get /p11-16/log/ --prefix --sort-by=MODIFY --order=ASCEND --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
ec etcd-0 get /p11-16/doc --print-value-only | sed -E 's/elector-[a-z0-9]+-/elector-/g'
CMD
  kubectl -n $A delete deploy elector --wait=true >/dev/null 2>&1
  kubectl -n $A delete lease p11-16-elector >/dev/null 2>&1
  ec etcd-0 del /p11-16/ --prefix >/dev/null 2>&1
}
echo '## step 6a (deliberate, no fencing): the holder is stopped for 24 s with a 10 s lease, the other replica takes over, the first resumes'
pause_drill false
echo '## step 6b: the same drill with a fencing token checked by the store'
pause_drill true

echo '## step 7: footprint'
run <<'CMD'
awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); if (v+0>m) m=v+0} END{printf "node container memory peak over the run: %.0f MiB\n", m}' mem.txt
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' $NODE
docker exec $NODE crictl stats -o json | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-16")) | select(((.memory.workingSetBytes.value // "0") | tonumber) > 0) | "\(.attributes.labels["io.kubernetes.pod.namespace"]) \(.attributes.metadata.name) \(((.memory.workingSetBytes.value // "0") | tonumber) / 1048576 | floor) MiB"' | sort
docker exec $NODE crictl stats -o json | jq -r '[.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p11-16")) | ((.memory.workingSetBytes.value // "0") | tonumber)] | "working set of the lab Pods, total: \(add / 1048576 | floor) MiB"'
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
CMD

echo '## step 8: clean up'
run <<'CMD'
helm -n $C uninstall chaos-mesh --wait | head -1
[ -n "$CM_OURS" ] && kubectl delete $(kubectl get crd -o name | grep chaos-mesh.org) --wait=false | wc -l
kubectl delete ns $E $A $C --wait=false
docker rmi $TOOLS | head -1
CMD
