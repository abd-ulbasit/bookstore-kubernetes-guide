#!/usr/bin/env bash
# Lab 02.03, CoreDNS operations, steps 6a to 6i. Tier A (kind).
#
# What it shows, on the cluster's own CoreDNS and on CoreDNS Pods it starts
# itself: a stub zone, where the cluster's CoreDNS forwards corp.internal to a
# second DNS server that is authoritative for it; the cache plugin's hit
# counters; a forward loop that the loop plugin catches (a deliberate failure);
# cluster-proportional-autoscaler changing the replica count of CoreDNS;
# NodeLocal DNSCache installed and answering on its link-local address; and
# the conntrack counter that the UDP DNS race shows up in (read, not forced).
#
# Run this ONLY against a kind cluster you own, from the repository root, with
# the context of that cluster current. It checks that the context starts with
# kind-. The cluster is the one examples/security-lab/kind builds, with one
# node and kindnet, where kube-proxy runs in iptables mode. Nothing here
# reaches a cloud account.
#
# What it creates. Three namespaces labelled restricted: p02-03-probe (a probe
# Pod), p02-03-corp (the corp.internal server) and p02-03-loop (the looping
# server). Every Pod there carries the baseline of the authoring spec, section
# 1. It also changes three things in kube-system and puts them back in the last
# step: the coredns ConfigMap (a stub zone block), the coredns Deployment's
# replica count (cluster-proportional-autoscaler writes it) and, for NodeLocal
# DNSCache, the DaemonSet node-local-dns with its ConfigMap and two Services.
# The autoscaler Deployment and its RBAC live in kube-system too, because the
# autoscaler scales a target in its own namespace.
#
# NodeLocal DNSCache cannot run under restricted: it uses the host network,
# adds NET_ADMIN, runs as root and mounts a host path (a lock file). It stays
# in kube-system, which the cluster's Pod Security default exempts, because its
# kube-dns-upstream Service has to select the CoreDNS Pods and a Service
# selects only in its own namespace.
#
# Tools and images. The NodeLocal manifest is downloaded from the Kubernetes
# tag v1.37.0 and checked against a pinned SHA-256, the hash of that file as
# the lab computed it on 2026-12-12. A mismatch stops the lab before it applies
# anything from the file. Third-party images are pinned by digest.
#
# The CoreDNS image's binary carries a file capability (cap_net_bind_service),
# so a container that drops ALL capabilities cannot even start it. The
# restricted profile allows adding that one capability back, as kubeadm's own
# CoreDNS Deployment does, so the CoreDNS Pods here drop ALL and add it.
#
# The step that makes a failure on purpose is labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

COREDNS=registry.k8s.io/coredns/coredns@sha256:900f9c109f7a33545d3c811516e8376df9019147b750f5ce3e254468769176ea # v1.14.6
NETSHOOT=nicolaka/netshoot@sha256:b09d9b21381f47a79b3cbcb30da25266dc17186ea00ae65e99fdc51396f48e70 # v0.16
CPA=registry.k8s.io/cpa/cluster-proportional-autoscaler@sha256:fd636b33485c7826fb20ef0688a83ee0910317dbb6c0c6f3ad14661c1db25def # 1.8.4
NODECACHE=registry.k8s.io/dns/k8s-dns-node-cache@sha256:bc6e64e2c85956af2fcc0aa720086410d41b4f31f378c9a92646fecc85cd4739 # 1.26.8
NLD_URL=https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.0/cluster/addons/dns/nodelocaldns/nodelocaldns.yaml
NLD_SHA=4e648f5d7e87dacdb72427ec60fa68461d7ef51debcf0e519146c42ff3afadb8

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
work=$(mktemp -d)
export work
ORIG_REPLICAS=$(kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}')
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' > "$work/Corefile.orig"
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
export NODE

# Refuse to start when the state to restore cannot be read, or when the cluster
# already runs something the cleanup would delete by name.
if [ -z "$ORIG_REPLICAS" ] || [ ! -s "$work/Corefile.orig" ]; then
  echo "refusing to run: could not read the coredns Deployment and ConfigMap" >&2
  rm -rf "$work"; exit 2
fi
for res in deploy/kube-dns-autoscaler ds/node-local-dns cm/kube-dns-autoscaler cm/node-local-dns; do
  if kubectl -n kube-system get "$res" >/dev/null 2>&1; then
    echo "refusing to run: $res already exists in kube-system and the cleanup would delete it" >&2
    rm -rf "$work"; exit 2
  fi
done

cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  kubectl -n kube-system delete deploy kube-dns-autoscaler --ignore-not-found >/dev/null 2>&1
  kubectl -n kube-system delete cm kube-dns-autoscaler node-local-dns --ignore-not-found >/dev/null 2>&1
  kubectl -n kube-system delete ds node-local-dns --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl -n kube-system delete svc kube-dns-upstream node-local-dns --ignore-not-found >/dev/null 2>&1
  kubectl -n kube-system delete sa kube-dns-autoscaler node-local-dns --ignore-not-found >/dev/null 2>&1
  kubectl -n kube-system delete role,rolebinding kube-dns-autoscaler --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterrole,clusterrolebinding p02-03-kube-dns-autoscaler --ignore-not-found >/dev/null 2>&1
  kubectl delete ns p02-03-probe p02-03-corp p02-03-loop --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  [ -s "$work/Corefile.orig" ] && kubectl -n kube-system patch cm coredns --type merge \
    -p "$(jq -n --rawfile c "$work/Corefile.orig" '{data:{Corefile:$c}}')" >/dev/null 2>&1
  [ -n "$ORIG_REPLICAS" ] && kubectl -n kube-system scale deploy coredns --replicas="$ORIG_REPLICAS" >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$work"' EXIT

# Poll a command until it prints the wanted text, for at most $3 seconds.
until_out() { local want=$1 cmd=$2 max=${3:-120} i=0; while [ $i -lt "$max" ]; do [ "$(eval "$cmd" 2>/dev/null)" = "$want" ] && return 0; sleep 2; i=$((i+2)); done; return 1; }

echo '## step 6a: the cluster, three restricted namespaces and a probe Pod'
run <<'CMD'
kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas} replicas, image {.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep -E '^mode:'
CMD
run <<'CMD'
for ns in p02-03-probe p02-03-corp p02-03-loop; do
  kubectl create namespace $ns
  kubectl label namespace $ns pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
  kubectl -n $ns create serviceaccount lab
  kubectl -n $ns patch serviceaccount lab -p '{"automountServiceAccountToken":false}'
done
CMD
cat > "$work/probe.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: dns-probe
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: probe
      image: $NETSHOOT
      command: ["sleep", "infinity"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl apply -n p02-03-probe -f "$work/probe.yaml"
kubectl -n p02-03-probe wait --for=condition=Ready pod/dns-probe --timeout=300s
CMD

echo '## step 6b: a stub zone, corp.internal served by a second DNS server'
cat > "$work/corp.yaml" <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: corp-dns
data:
  Corefile: |
    corp.internal:5353 {
        errors
        ready
        file /etc/coredns/db.corp.internal
    }
  db.corp.internal: |
    \$ORIGIN corp.internal.
    \$TTL 30
    @      IN SOA ns.corp.internal. hostmaster.corp.internal. 1 7200 3600 1209600 30
           IN NS  ns.corp.internal.
    ns     IN A   10.255.0.53
    ledger IN A   10.20.30.40
    vault  IN A   10.20.30.41
---
apiVersion: v1
kind: Pod
metadata:
  name: corp-dns
  labels:
    app.kubernetes.io/name: corp-dns
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: coredns
      image: $COREDNS
      args: ["-conf", "/etc/coredns/Corefile"]
      ports:
        - {name: dns, containerPort: 5353, protocol: UDP}
        - {name: dns-tcp, containerPort: 5353, protocol: TCP}
      readinessProbe:
        httpGet: {path: /ready, port: 8181}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
          add: ["NET_BIND_SERVICE"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: zone, mountPath: /etc/coredns, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: zone
      configMap:
        name: corp-dns
    - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: corp-dns
spec:
  selector:
    app.kubernetes.io/name: corp-dns
  ports:
    - {name: dns, port: 53, protocol: UDP, targetPort: 5353}
    - {name: dns-tcp, port: 53, protocol: TCP, targetPort: 5353}
YAML
run <<'CMD'
kubectl apply -n p02-03-corp -f "$work/corp.yaml"
kubectl -n p02-03-corp wait --for=condition=Ready pod/corp-dns --timeout=180s
kubectl -n p02-03-corp get svc corp-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
CMD
CORP_IP=$(kubectl -n p02-03-corp get svc corp-dns -o jsonpath='{.spec.clusterIP}')
export CORP_IP
echo "# Before the change, the cluster's CoreDNS does not know the zone: it forwards the name upstream."
run <<'CMD'
kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments ledger.corp.internal. | grep -E 'status:|ANSWER:'
CMD
# The new block is appended to the Corefile that is there now. forward takes an
# IP address, not a name, so the Service's ClusterIP goes in.
{ cat "$work/Corefile.orig"; printf '\ncorp.internal:53 {\n    errors\n    cache 30\n    forward . %s\n}\n' "$CORP_IP"; } > "$work/Corefile.stub"
run <<'CMD'
kubectl -n kube-system patch cm coredns --type merge -p "$(jq -n --rawfile c "$work/Corefile.stub" '{data:{Corefile:$c}}')"
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | tail -5
CMD
echo "# The reload plugin picks the change up within about a minute; poll until the zone answers."
# Every CoreDNS Pod reloads on its own, so wait until each of them answers.
all_answer() {
  local ip
  for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
    [ "$(kubectl -n p02-03-probe exec dns-probe -- dig +short +time=2 +tries=1 @"$ip" ledger.corp.internal.)" = 10.20.30.40 ] || return 1
  done
}
for i in $(seq 90); do all_answer && break; sleep 2; done
run <<'CMD'
kubectl -n p02-03-probe exec dns-probe -- dig +noall +answer ledger.corp.internal. vault.corp.internal.
kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments nosuch.corp.internal. | grep -E 'status:|flags:'
kubectl -n p02-03-probe exec dns-probe -- dig +short kubernetes.default.svc.cluster.local.
CMD

echo '## step 6c: the cache plugin and its counters'
run <<'CMD'
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  kubectl -n p02-03-probe exec dns-probe -- curl -s "http://$ip:9153/metrics"
done | awk '/^coredns_cache_(hits|requests)_total/ && /corp.internal/ {k=$1; gsub(/,view=""/,"",k); n[k]+=$2} END {for (k in n) print k, n[k]}' | sort
CMD
run <<'CMD'
for i in $(seq 20); do kubectl -n p02-03-probe exec dns-probe -- dig +short ledger.corp.internal.; done | sort | uniq -c
for i in $(seq 10); do kubectl -n p02-03-probe exec dns-probe -- dig +noall +comments nosuch.corp.internal. | grep -c NXDOMAIN; done | sort | uniq -c
CMD
run <<'CMD'
for ip in $(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[*].status.podIP}'); do
  kubectl -n p02-03-probe exec dns-probe -- curl -s "http://$ip:9153/metrics"
done | awk '/^coredns_cache_(hits|requests)_total/ && /corp.internal/ {k=$1; gsub(/,view=""/,"",k); n[k]+=$2} END {for (k in n) print k, n[k]}' | sort
CMD
echo "# One Pod's cache keeps the answer for its TTL: the TTL counts down between two queries."
run <<'CMD'
IP=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
kubectl -n p02-03-probe exec dns-probe -- dig @$IP +noall +answer ledger.corp.internal.
sleep 5
kubectl -n p02-03-probe exec dns-probe -- dig @$IP +noall +answer ledger.corp.internal.
CMD

echo '## step 6d: a forward loop (deliberate), caught by the loop plugin'
cat > "$work/loopy.yaml" <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: loopy
data:
  Corefile: |
    .:53 {
        errors
        forward . /etc/resolv.conf
        loop
    }
---
apiVersion: v1
kind: Pod
metadata:
  name: loopy
spec:
  serviceAccountName: lab
  automountServiceAccountToken: false
  # The Pod's resolv.conf names only 127.0.0.1, as a node's does when
  # systemd-resolved is its cache. The Corefile forwards to that file.
  dnsPolicy: None
  dnsConfig:
    nameservers: ["127.0.0.1"]
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: coredns
      image: $COREDNS
      args: ["-conf", "/etc/coredns/Corefile"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
          add: ["NET_BIND_SERVICE"]
      resources:
        requests: {cpu: 10m, memory: 32Mi}
        limits: {memory: 128Mi}
      volumeMounts:
        - {name: conf, mountPath: /etc/coredns, readOnly: true}
        - {name: tmp, mountPath: /tmp}
  volumes:
    - name: conf
      configMap:
        name: loopy
    - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl apply -n p02-03-loop -f "$work/loopy.yaml"
CMD
for i in $(seq 90); do
  r=$(kubectl -n p02-03-loop get pod loopy -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null)
  [ "${r:-0}" -ge 2 ] && break
  sleep 4
done
run <<'CMD'
kubectl -n p02-03-loop get pod loopy
kubectl -n p02-03-loop logs loopy --tail=4
kubectl -n p02-03-loop get pod loopy -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} exit {.status.containerStatuses[0].lastState.terminated.exitCode}{"\n"}'
CMD
echo "# The fix: forward to a server that is not this one. The Pod starts and stays up."
run <<'CMD'
kubectl -n p02-03-loop delete pod loopy --wait=true
sed "s#forward . /etc/resolv.conf#forward . $CORP_IP#" "$work/loopy.yaml" | kubectl apply -n p02-03-loop -f -
kubectl -n p02-03-loop wait --for=condition=Ready pod/loopy --timeout=120s
CMD
sleep 40
run <<'CMD'
kubectl -n p02-03-loop get pod loopy
kubectl -n p02-03-probe exec dns-probe -- dig +short @$(kubectl -n p02-03-loop get pod loopy -o jsonpath='{.status.podIP}') ledger.corp.internal.
CMD

echo '## step 6e: cluster-proportional-autoscaler scaling CoreDNS'
cat > "$work/cpa.yaml" <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
automountServiceAccountToken: true # this one calls the API
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p02-03-kube-dns-autoscaler
rules:
  - apiGroups: [""]
    resources: ["nodes"]
    verbs: ["list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p02-03-kube-dns-autoscaler
subjects:
  - {kind: ServiceAccount, name: kube-dns-autoscaler, namespace: kube-system}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p02-03-kube-dns-autoscaler
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
rules:
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    resourceNames: ["coredns"]
    verbs: ["get", "update"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
subjects:
  - {kind: ServiceAccount, name: kube-dns-autoscaler, namespace: kube-system}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: kube-dns-autoscaler
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kube-dns-autoscaler
  namespace: kube-system
spec:
  replicas: 1
  selector:
    matchLabels:
      k8s-app: kube-dns-autoscaler
  template:
    metadata:
      labels:
        k8s-app: kube-dns-autoscaler
    spec:
      serviceAccountName: kube-dns-autoscaler
      automountServiceAccountToken: true
      priorityClassName: system-cluster-critical
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: autoscaler
          image: $CPA
          command:
            - /cluster-proportional-autoscaler
            - --namespace=kube-system
            - --configmap=kube-dns-autoscaler
            - --target=deployment/coredns
            - --default-params={"linear":{"coresPerReplica":256,"nodesPerReplica":16,"preventSinglePointFailure":true,"includeUnschedulableNodes":true}}
            - --logtostderr=true
            - --v=2
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 20m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} cpu={.status.capacity.cpu}{"\n"}{end}'
kubectl -n kube-system get deploy coredns
CMD
run <<'CMD'
kubectl apply -f "$work/cpa.yaml"
kubectl -n kube-system rollout status deploy/kube-dns-autoscaler --timeout=180s
CMD
echo "# With the documented default parameters, one node and 4 or more cores, the formula gives 1."
until_out 1 "kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}'" 120
run <<'CMD'
kubectl -n kube-system get cm kube-dns-autoscaler -o jsonpath='{.data.linear}{"\n"}'
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas}{"\n"}'
CMD
run <<'CMD'
kubectl -n kube-system patch cm kube-dns-autoscaler --type merge -p '{"data":{"linear":"{\"coresPerReplica\":1,\"nodesPerReplica\":1,\"min\":2,\"max\":3,\"preventSinglePointFailure\":true}"}}'
CMD
until_out 3 "kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}'" 120
kubectl -n kube-system rollout status deploy/coredns --timeout=120s >/dev/null 2>&1
run <<'CMD'
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas} desired, {.status.readyReplicas} ready{"\n"}'
kubectl -n kube-system logs deploy/kube-dns-autoscaler --tail=4
CMD

echo '## step 6f: NodeLocal DNSCache'
run <<'CMD'
curl -fsSL -o "$work/nodelocaldns.yaml" "$NLD_URL" && echo "$NLD_SHA  $work/nodelocaldns.yaml" | sha256sum -c - 2>&1 | sed "s#$work/##"
CMD
# The run block above prints the check, but its pipeline status is sed's. This
# silent gate is what stops the lab: nothing from the file is applied unless
# its hash is the pinned one.
if [ "$(sha256sum "$work/nodelocaldns.yaml" 2>/dev/null | cut -d' ' -f1)" != "$NLD_SHA" ]; then
  echo 'NodeLocal manifest hash mismatch' >&2
  exit 3
fi
echo "# iptables mode: the Pods listen on the link-local address and on the kube-dns ClusterIP."
run <<'CMD'
coredns=$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')
sed -e "s/__PILLAR__LOCAL__DNS__/169.254.20.10/g" -e "s/__PILLAR__DNS__DOMAIN__/cluster.local/g" \
    -e "s/__PILLAR__DNS__SERVER__/$coredns/g" \
    -e "s#registry.k8s.io/dns/k8s-dns-node-cache:1.26.8#$NODECACHE#" \
    "$work/nodelocaldns.yaml" > "$work/nodelocaldns.local.yaml"
grep -E 'image:|-localip' "$work/nodelocaldns.local.yaml"
kubectl apply -f "$work/nodelocaldns.local.yaml"
kubectl -n kube-system rollout status ds/node-local-dns --timeout=240s
CMD
run <<'CMD'
kubectl -n kube-system get ds node-local-dns
docker exec "$NODE" ip -4 -br addr show dev nodelocaldns
CMD
echo "# node-cache adds its NOTRACK rules at its first sync, up to a minute after it starts; wait for them."
for i in $(seq 60); do [ "$(docker exec "$NODE" iptables-save -t raw | grep -c NOTRACK)" -gt 0 ] && break; sleep 2; done
run <<'CMD'
docker exec "$NODE" iptables-save -t raw | grep NOTRACK | head -4
CMD
run <<'CMD'
kubectl -n p02-03-probe exec dns-probe -- dig @169.254.20.10 +noall +answer kubernetes.default.svc.cluster.local.
kubectl -n p02-03-probe exec dns-probe -- dig +short +identify kubernetes.default.svc.cluster.local.
CMD
echo "# The cache counters of the node-local Pod, then 20 queries through the Pod's own resolver, then the counters again."
run <<'CMD'
kubectl -n p02-03-probe exec dns-probe -- curl -s http://169.254.20.10:9253/metrics | grep -E '^coredns_cache_(hits|requests)_total.*cluster.local' | sed 's/,view=""//'
for i in $(seq 20); do kubectl -n p02-03-probe exec dns-probe -- dig +short kubernetes.default.svc.cluster.local.; done | sort | uniq -c
kubectl -n p02-03-probe exec dns-probe -- curl -s http://169.254.20.10:9253/metrics | grep -E '^coredns_cache_(hits|requests)_total.*cluster.local' | sed 's/,view=""//'
CMD
echo "# A stub zone is not inherited: node-local-dns has its own Corefile. Add the zone there too."
run <<'CMD'
kubectl -n kube-system get cm node-local-dns -o jsonpath='{.data.Corefile}' > "$work/nld.Corefile"
printf '\ncorp.internal:53 {\n    errors\n    cache 30\n    reload\n    loop\n    bind 169.254.20.10 %s\n    forward . %s\n    prometheus :9253\n}\n' \
  "$(kubectl get svc kube-dns -n kube-system -o jsonpath='{.spec.clusterIP}')" "$CORP_IP" >> "$work/nld.Corefile"
kubectl -n kube-system patch cm node-local-dns --type merge -p "$(jq -n --rawfile c "$work/nld.Corefile" '{data:{Corefile:$c}}')"
kubectl -n kube-system rollout restart ds/node-local-dns
kubectl -n kube-system rollout status ds/node-local-dns --timeout=240s
CMD
until_out 10.20.30.40 "kubectl -n p02-03-probe exec dns-probe -- dig @169.254.20.10 +short ledger.corp.internal." 60
run <<'CMD'
kubectl -n p02-03-probe exec dns-probe -- dig @169.254.20.10 +noall +answer ledger.corp.internal.
CMD

echo '## step 6g: the conntrack counter behind 5 second DNS timeouts (read, not forced)'
run <<'CMD'
uname -r
docker exec "$NODE" conntrack -S | sed -E 's/.*insert_failed=([0-9]+).*/\1/' | awk '{s+=$1} END {print "insert_failed since boot, all CPUs: " s}'
kubectl -n p02-03-probe exec dns-probe -- cat /etc/resolv.conf | sed -E 's/^search .*/search <the Pod search list>/'
CMD

echo '## step 6h: the footprint at its peak'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
cat /proc/pressure/memory
CMD

echo '## step 6i: put everything back'
cleanup
run <<'CMD'
kubectl get ns | grep -c p02-03
kubectl -n kube-system get deploy coredns -o jsonpath='coredns replicas: {.spec.replicas}{"\n"}'
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | grep -c corp.internal
kubectl -n kube-system get ds,deploy -o name | grep -c -E 'node-local-dns|kube-dns-autoscaler'
docker exec "$NODE" ip -4 -br addr show dev nodelocaldns 2>&1 | tail -1
CMD
echo '## done'
