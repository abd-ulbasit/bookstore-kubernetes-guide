#!/usr/bin/env bash
# Chapter 19.02: cgroups v2, CPU throttling and pressure stall information.
# Tier A (kind, one node).
#
# This lab makes and deletes its own kind cluster, p19-02-cgroups: one node on
# Kubernetes 1.37.0, with the guide's restricted-by-default Pod Security
# configuration. Its etcd runs with --unsafe-no-fsync, which is for disposable
# lab clusters only: the lab host's disk is slow, and nothing here keeps data.
# The kubectl context must start with kind-. It runs only against that cluster
# and nothing in it reaches a cloud.
#
# A kind node is a container, so its cgroup tree is a subtree of the host's.
# The lab reads that tree with docker exec: where a Pod lives for each QoS
# class, what a CPU request and limit become, throttling counters under a busy
# loop and under a small HTTP server, pressure stall information (PSI) per
# container and per node, and Memory QoS and swap on this node. It briefly pins
# the node container to one host CPU with docker update, to make two busy Pods
# contend, and restores the CPUs afterwards. It edits the kubelet configuration
# inside the node once, to enable memory throttling, which is lab-only.
#
# One namespace, p19-02-lab, labelled restricted. Every Pod carries the
# baseline from 01.01: no ServiceAccount token, non-root, RuntimeDefault
# seccomp, no privilege escalation, a read-only root filesystem, all
# capabilities dropped, and a pinned busybox image. The Pods differ only in
# resources, because resources are what the lab is about. Setting no resources
# at all (the BestEffort Pods) is deliberate and labelled where it happens.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

CLUSTER=p19-02-cgroups
NODE=$CLUSTER-control-plane
NS=p19-02-lab
# busybox:1.36, pinned by digest (the image 05.02 uses). Its httpd and awk are
# all the lab needs.
BB=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
# The Kubernetes 1.37.0 node image kind v0.33.0 publishes, pinned by digest.
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
CG=/sys/fs/cgroup
work=$(mktemp -d) && cd "$work" || exit 1
ORIG_CPUS=""
SAMPLER=""
CREATED=""

cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  [ -n "$ORIG_CPUS" ] && docker update --cpuset-cpus="$ORIG_CPUS" "$NODE" >/dev/null 2>&1
  [ -n "$CREATED" ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists" >&2
  exit 2
fi

# Sample the node container's memory every few seconds, for the peak at the end.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/,"",v); v*=1024} else sub(/MiB/,"",v); print v}'; sleep 4; done ) >"$work/mem.log" &
SAMPLER=$!
echo '## step 0: a one-node kind cluster that this script owns'
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
YAML
CREATED=1 # from here the cluster is this script's, and cleanup deletes it
kind create cluster --config kind.yaml --wait 300s >/dev/null 2>kind.err || { cat kind.err; echo "kind did not create $CLUSTER" >&2; exit 1; }
ctx=$(kubectl config current-context)
[ "$ctx" = "kind-$CLUSTER" ] || { echo "refusing: context $ctx" >&2; exit 2; }
echo "context: ${ctx/$CLUSTER/<cluster>}"
kubectl wait --for=condition=Ready "node/$NODE" --timeout=180s
echo

# The container cgroup directory of a Pod's only container, inside the node.
cgdir() {
  local cid
  cid=$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.containerStatuses[0].containerID}' | sed 's#.*://##')
  docker exec "$NODE" find $CG -type d -name "cri-containerd-$cid.scope" | head -1
}
# A complete restricted Pod: NAME, then resources, command, and extra mounts and
# volumes as YAML flow text (blank when unused).
mkpod() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BB
      $3
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      $2
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        $4
  volumes:
    - {name: tmp, emptyDir: {}}
    $5
YAML
}
SLEEP='command: ["sleep", "3600"]'
SPIN='command: ["sh", "-c", "while :; do :; done"]'
# Apply a Pod from mkpod, and wait for it.
launch() { mkpod "$@" | kubectl apply -f - >/dev/null; kubectl -n $NS wait --for=condition=Ready "pod/$1" --timeout=120s >/dev/null; }
# Two cpu.stat reads of a Pod's container N seconds apart, and what changed.
cpu_delta() {
  local d t0 t1
  d=$(cgdir "$1")
  docker exec "$NODE" cat "$d/cpu.stat" >"a-$1.txt"; t0=$(date +%s%N)
  sleep "$2"
  docker exec "$NODE" cat "$d/cpu.stat" >"b-$1.txt"; t1=$(date +%s%N)
  awk -v s="$1" -v dt="$(( (t1 - t0) / 1000 ))" 'NR==FNR{a[$1]=$2;next}{b[$1]=$2}
    END{p=b["nr_periods"]-a["nr_periods"]; t=b["nr_throttled"]-a["nr_throttled"];
      printf "%s: %.0fm of CPU used; %d periods, %d throttled", s, (b["usage_usec"]-a["usage_usec"])*1000/dt, p, t;
      if (p > 0) printf " (%.0f%%)", 100*t/p;
      printf "; %.0f ms throttled\n", (b["throttled_usec"]-a["throttled_usec"])/1000}' "a-$1.txt" "b-$1.txt"
}
# Latency of N requests to a web Pod, from the node, with the CPU it used.
bench() {
  local d ip t0 t1
  d=$(cgdir "$1"); ip=$(kubectl -n $NS get pod "$1" -o jsonpath='{.status.podIP}')
  docker exec "$NODE" cat "$d/cpu.stat" >a.txt; t0=$(date +%s%N)
  for i in $(seq 1 "$2"); do
    docker exec "$NODE" curl -s -o /dev/null -w '%{time_total}\n' "http://$ip:8080/cgi-bin/work?n=$WORK_N"; sleep 0.3
  done | sort -n | awk -v s="$1" '{v[NR]=$1} END{printf "%s: %d requests, min %.0f ms, median %.0f ms, max %.0f ms\n", s, NR, v[1]*1000, v[int((NR+1)/2)]*1000, v[NR]*1000}'
  docker exec "$NODE" cat "$d/cpu.stat" >b.txt; t1=$(date +%s%N)
  awk -v dt="$(( (t1 - t0) / 1000 ))" 'NR==FNR{a[$1]=$2;next}{b[$1]=$2}
    END{p=b["nr_periods"]-a["nr_periods"]; t=b["nr_throttled"]-a["nr_throttled"];
      printf "    average CPU %.0fm; %d periods, %d throttled\n", (b["usage_usec"]-a["usage_usec"])*1000/dt, p, t}' a.txt b.txt
}

echo '## step 1: what the node is: cgroup version, controllers, kubelet and runtime'
run <<'CMD'
docker exec "$NODE" stat -fc %T /sys/fs/cgroup
CMD
run <<'CMD'
docker exec "$NODE" cat /sys/fs/cgroup/cgroup.controllers
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/configz" | jq -c '.kubeletconfig | {cgroupDriver, cgroupRoot, cpuCFSQuota, failCgroupV1, memoryThrottlingFactor, memoryReservationPolicy, memorySwap, failSwapOn, featureGates}'
CMD
run <<'CMD'
kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.kubeletVersion} {.status.nodeInfo.containerRuntimeVersion}{"\n"}'; docker exec "$NODE" runc --version | head -1
CMD

echo '## step 2: a namespace at restricted, and one Pod for each QoS class'
run <<'CMD'
kubectl create namespace "$NS" && kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
CMD
# Guaranteed: requests equal limits for CPU and memory. Burstable: a CPU request
# and a memory limit, but no CPU limit. BestEffort: nothing at all, deliberately.
mkpod qos-guaranteed 'resources: {requests: {cpu: 200m, memory: 32Mi}, limits: {cpu: 200m, memory: 32Mi}}' "$SLEEP" '' '' >qos-guaranteed.yaml
mkpod qos-burstable 'resources: {requests: {cpu: 250m, memory: 32Mi}, limits: {memory: 64Mi}}' "$SLEEP" '' '' >qos-burstable.yaml
mkpod qos-besteffort '' "$SLEEP" '' '' >qos-besteffort.yaml
run <<'CMD'
cat qos-guaranteed.yaml
CMD
run <<'CMD'
kubectl apply -f qos-guaranteed.yaml -f qos-burstable.yaml -f qos-besteffort.yaml && kubectl -n $NS wait --for=condition=Ready pod --all --timeout=120s
CMD
run <<'CMD'
kubectl -n $NS get pods -o custom-columns=NAME:.metadata.name,QOS:.status.qosClass,CPU_REQ:.spec.containers[0].resources.requests.cpu,CPU_LIM:.spec.containers[0].resources.limits.cpu
CMD

echo '## step 3: the cgroup tree: from the Pod UID down to the container'
run <<'CMD'
docker exec "$NODE" find $CG -maxdepth 3 -type d -name '*kubepods*'
CMD
run <<'CMD'
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "$p uid=$(kubectl -n $NS get pod $p -o jsonpath='{.metadata.uid}')"; cgdir $p; done
CMD
run <<'CMD'
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.weight cpu.max memory.min memory.low memory.high memory.max memory.swap.max"; done
CMD
echo '## step 3b: the same files one level up, on the Pod cgroup, and the kernel OOM score of each container'
run <<'CMD'
for p in qos-guaranteed qos-burstable qos-besteffort; do echo "== $p"; docker exec "$NODE" sh -c "d=\$(dirname $(cgdir $p)); cd \$d && grep -H . cpu.weight cpu.max memory.max; echo oom_score_adj:\$(cat /proc/\$(head -1 $(cgdir $p)/cgroup.procs)/oom_score_adj)"; done
CMD

echo '## step 4: a busy loop under a 200m limit, then one with no limit'
mkpod spin-limited 'resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {cpu: 200m, memory: 16Mi}}' "$SPIN" '' '' >spin-limited.yaml
mkpod spin-free 'resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {memory: 16Mi}}' "$SPIN" '' '' >spin-free.yaml
run <<'CMD'
kubectl apply -f spin-limited.yaml -f spin-free.yaml && kubectl -n $NS wait --for=condition=Ready pod/spin-limited pod/spin-free --timeout=120s
CMD
run <<'CMD'
docker exec "$NODE" sh -c "cd $(cgdir spin-limited) && grep -H . cpu.max cpu.weight"; docker exec "$NODE" sh -c "cd $(cgdir spin-free) && grep -H . cpu.max cpu.weight"
CMD
sleep 5
run <<'CMD'
cpu_delta spin-limited 15 & p=$!; cpu_delta spin-free 15; wait $p
CMD
echo '## step 4b: PSI of the two containers: the throttled one waits, the free one does not'
run <<'CMD'
for p in spin-limited spin-free; do echo "== $p"; docker exec "$NODE" cat $(cgdir $p)/cpu.pressure; done
CMD
run <<'CMD'
for p in spin-limited spin-free; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.stat"; done
CMD
kubectl delete pod spin-free --wait=false >/dev/null 2>&1

echo '## step 5: request latency of a small HTTP server under a 200m limit, a wide limit and no limit'
# A busybox httpd CGI that burns CPU for about 40 ms per request (the loop count
# comes from the query string and is calibrated below), so a request is a short
# burst and the average CPU stays low.
kubectl -n $NS create configmap cgi --from-literal=work='#!/bin/sh
echo "Content-Type: text/plain"
echo
/bin/awk -v n="${QUERY_STRING#n=}" "BEGIN { for (i = 0; i < n; i++) s += i; printf \"%.0f\\n\", s }"' >/dev/null
HTTPD='command: ["httpd", "-f", "-p", "8080", "-h", "/www"]'
CGIVM='- {name: cgi, mountPath: /www/cgi-bin}'
# 365 is the decimal form of mode 0555, so the script can run.
CGIVOL='- {name: cgi, configMap: {name: cgi, defaultMode: 365}}'
mkpod web-limited 'resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {cpu: 200m, memory: 32Mi}}' "$HTTPD" "$CGIVM" "$CGIVOL" >web-limited.yaml
mkpod web-wide 'resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {cpu: 500m, memory: 32Mi}}' "$HTTPD" "$CGIVM" "$CGIVOL" >web-wide.yaml
mkpod web-free 'resources: {requests: {cpu: 100m, memory: 16Mi}, limits: {memory: 32Mi}}' "$HTTPD" "$CGIVM" "$CGIVOL" >web-free.yaml
run <<'CMD'
kubectl apply -f web-limited.yaml -f web-wide.yaml -f web-free.yaml && kubectl -n $NS wait --for=condition=Ready pod/web-limited pod/web-wide pod/web-free --timeout=120s
CMD
echo '## step 5a: calibrate the work per request to about 40 ms of CPU on this host, with no limit'
WEBIP=$(kubectl -n $NS get pod web-free -o jsonpath='{.status.podIP}')
for i in 1 2 3; do ms=$(docker exec "$NODE" curl -s -o /dev/null -w '%{time_total}' "http://$WEBIP:8080/cgi-bin/work?n=2000000" | awk '{printf "%d", $1*1000}'); done
WORK_N=$(( 2000000 * 40 / (ms > 0 ? ms : 1) ))
echo "2000000 loop iterations took $ms ms, so a request does $WORK_N iterations"
run <<'CMD'
docker exec "$NODE" curl -s -m 20 -w 'HTTP %{http_code} in %{time_total}s\n' "http://$WEBIP:8080/cgi-bin/work?n=$WORK_N"
CMD
run <<'CMD'
bench web-free 25
CMD
run <<'CMD'
bench web-wide 25
CMD
run <<'CMD'
bench web-limited 25
CMD

echo '## step 5b: the kubelet reports the same counters, which is what the throttling query reads'
echo '# cAdvisor samples on its own interval, so the Pod sits idle for 25 seconds first'
sleep 25
run <<'CMD'
docker exec "$NODE" cat $(cgdir web-limited)/cpu.stat
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_cpu_cfs_(periods|throttled_periods|throttled_seconds)_total\{.*container="app".*pod="web-limited"' | sed -E 's/\{.*\} / /' | awk '{print $1, $2}'
CMD
kubectl delete pod web-wide web-free --wait=false >/dev/null 2>&1

echo '## step 6: CPU weight under real contention: the node pinned to one CPU, two busy Pods'
ORIG_CPUS=$(docker exec "$NODE" cat $CG/cpuset.cpus.effective)
echo "# the node container's CPUs before the pin: $ORIG_CPUS"
# The Pods wait for a file before they spin, so they start together and the API
# server is not starved while they come up.
GATE='command: ["sh", "-c", "while [ ! -e /tmp/go ]; do sleep 1; done; while :; do :; done"]'
mkpod spin-big 'resources: {requests: {cpu: "1", memory: 8Mi}, limits: {memory: 16Mi}}' "$GATE" '' '' >spin-big.yaml
mkpod spin-small 'resources: {requests: {cpu: 100m, memory: 8Mi}, limits: {memory: 16Mi}}' "$GATE" '' '' >spin-small.yaml
run <<'CMD'
kubectl apply -f spin-big.yaml -f spin-small.yaml && kubectl -n $NS wait --for=condition=Ready pod/spin-big pod/spin-small --timeout=120s
CMD
run <<'CMD'
for p in spin-big spin-small; do docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . cpu.weight cpu.max"; done
CMD
echo '# deliberate: pin the node container to host CPU 0 so the Pods must share one CPU'
run <<'CMD'
docker update --cpuset-cpus=0 "$NODE"; docker exec "$NODE" cat $CG/cpuset.cpus.effective
CMD
kubectl -n $NS exec spin-big -- touch /tmp/go; kubectl -n $NS exec spin-small -- touch /tmp/go
sleep 3
dbig=$(cgdir spin-big); dsmall=$(cgdir spin-small)
run <<'CMD'
cpu_delta spin-big 20 & p=$!; cpu_delta spin-small 20; wait $p
CMD
echo '## step 6b: PSI under contention: the Pods, then the node container, then the host'
run <<'CMD'
for p in spin-big spin-small; do echo "== $p"; docker exec "$NODE" cat $(cgdir $p)/cpu.pressure; done
CMD
run <<'CMD'
echo "== node container cgroup"; docker exec "$NODE" cat $CG/cpu.pressure; echo "== /proc/pressure/cpu inside the node (the host's, not the node's)"; docker exec "$NODE" cat /proc/pressure/cpu
CMD
echo '## step 6c: the kubelet exposes PSI: Summary API and the cAdvisor endpoint'
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/stats/summary" | jq -c '.node.cpu.psi, (.pods[] | select(.podRef.name == "spin-big") | .containers[0].cpu.psi)'
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -o '^container_pressure_[a-z_]*' | sort -u
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_pressure_cpu_(waiting|stalled)_seconds_total\{.*container="app".*pod="spin-(big|small)"' | sed -E 's/\{.*pod="([^"]*)".*\} / \1 /' | awk '{print $1, $2, $3}'
CMD
docker update --cpuset-cpus="$ORIG_CPUS" "$NODE" >/dev/null 2>&1; ORIG_CPUS=""
kubectl delete pod spin-big spin-small spin-limited --wait=false >/dev/null 2>&1
run <<'CMD'
docker exec "$NODE" cat $CG/cpuset.cpus.effective
CMD

echo '## step 6d: who may read these endpoints: a ServiceAccount with nodes/metrics and nodes/stats only'
cat >psi-reader.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: psi-reader
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p19-02-psi-reader
rules:
  - apiGroups: [""]
    resources: ["nodes/metrics", "nodes/stats"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p19-02-psi-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p19-02-psi-reader
subjects:
  - kind: ServiceAccount
    name: psi-reader
    namespace: $NS
YAML
run <<'CMD'
kubectl apply -f psi-reader.yaml
CMD
run <<'CMD'
for r in metrics stats proxy; do echo "nodes/$r: $(kubectl auth can-i get nodes --subresource=$r --as=system:serviceaccount:$NS:psi-reader)"; done
CMD
# The kubelet checks each request itself, so the lab calls its port from inside the node.
run <<'CMD'
TOKEN=$(kubectl -n $NS create token psi-reader --duration=10m); for path in /metrics/cadvisor /stats/summary /configz /pods; do echo "$path: HTTP $(docker exec "$NODE" curl -sk -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" https://127.0.0.1:10250$path)"; done
CMD
echo '## step 7: Memory QoS and swap on 1.37, first with the kubelet defaults'
echo '# The MemoryQoS gate is on by default in 1.37, but memoryThrottlingFactor is unset, so nothing is written.'
mkpod memfill-default 'resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}' "$SLEEP" '- {name: fill, mountPath: /fill}' '- {name: fill, emptyDir: {medium: Memory, sizeLimit: 64Mi}}' >memfill-default.yaml
run <<'CMD'
kubectl apply -f memfill-default.yaml && kubectl -n $NS wait --for=condition=Ready pod/memfill-default --timeout=120s
CMD
run <<'CMD'
docker exec "$NODE" sh -c "cd $(cgdir memfill-default) && grep -H . memory.high memory.low memory.min memory.max memory.swap.max"; docker exec "$NODE" grep -i '^swap' /proc/meminfo
CMD
# Fill the memory-backed emptyDir to 54 MiB: inside the 64 MiB limit, above 48 MiB.
fill() { # pod
  kubectl -n $NS exec "$1" -- dd if=/dev/zero of=/fill/f bs=1M count=54 2>&1 | tail -1 &
  pid=$!
  sleep 12
  docker exec "$NODE" sh -c "cd $(cgdir "$1") && grep -H . memory.current memory.events memory.pressure"
  wait $pid
}
echo '## step 7b: 54 MiB of tmpfs in that Pod: no memory.high, so no throttling and no pressure'
run <<'CMD'
fill memfill-default
CMD

echo '## step 7c: lab-only change: memory throttling factor 0.5 and tiered reservation, kubelet restarted'
run <<'CMD'
docker exec "$NODE" sh -c "printf 'memoryThrottlingFactor: 0.5\nmemoryReservationPolicy: TieredReservation\n' >> /var/lib/kubelet/config.yaml && systemctl restart kubelet"; sleep 15; kubectl wait --for=condition=Ready "node/$NODE" --timeout=120s
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/configz" | jq -c '.kubeletconfig | {memoryThrottlingFactor, memoryReservationPolicy, featureGates}'
CMD
mkpod memfill-qos 'resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}' "$SLEEP" '- {name: fill, mountPath: /fill}' '- {name: fill, emptyDir: {medium: Memory, sizeLimit: 64Mi}}' >memfill-qos.yaml
mkpod qos-guaranteed-2 'resources: {requests: {cpu: 200m, memory: 32Mi}, limits: {cpu: 200m, memory: 32Mi}}' "$SLEEP" '' '' >qos-guaranteed-2.yaml
run <<'CMD'
kubectl apply -f memfill-qos.yaml -f qos-guaranteed-2.yaml && kubectl -n $NS wait --for=condition=Ready pod/memfill-qos pod/qos-guaranteed-2 --timeout=120s
CMD
run <<'CMD'
for p in memfill-qos qos-guaranteed-2; do echo "== $p"; docker exec "$NODE" sh -c "cd $(cgdir $p) && grep -H . memory.high memory.low memory.min memory.max"; done
CMD
run <<'CMD'
echo "== the Pod that was already running keeps what it had"; docker exec "$NODE" sh -c "cd $(cgdir memfill-default) && grep -H . memory.high memory.low memory.min"
CMD
run <<'CMD'
echo "== the ancestors: the kubepods cgroup and the Burstable slice"; docker exec "$NODE" sh -c "for d in \$(find $CG -maxdepth 3 -type d \( -name '*kubepods.slice' -o -name '*kubepods-burstable.slice' \)); do grep -H . \$d/memory.min \$d/memory.low | sed 's#$CG/##'; done"
CMD
echo '## step 7d: the same 54 MiB, now above memory.high (48 MiB) and under memory.max (64 MiB)'
run <<'CMD'
fill memfill-qos
CMD
run <<'CMD'
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" | grep -E '^container_pressure_memory_(waiting|stalled)_seconds_total\{.*container="app".*pod="memfill-(default|qos)"' | sed -E 's/\{.*pod="([^"]*)".*\} / \1 /' | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
kubectl -n $NS get pod memfill-default memfill-qos -o custom-columns=NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,PHASE:.status.phase
CMD

echo '## step 8: I/O pressure exists too (it is read, not stressed, to spare the lab host disk)'
run <<'CMD'
docker exec "$NODE" cat $CG/io.pressure
CMD

echo '## step 9: footprint of the lab host, measured'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' "$NODE"
CMD
run <<'CMD'
sort -n "$work/mem.log" | awk '{v[NR]=$1} END{printf "node container memory: peak %.0f MiB over %d samples\n", v[NR], NR}'
CMD
run <<'CMD'
cat /proc/pressure/memory
CMD
echo '## step 10: cleanup'
run <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
