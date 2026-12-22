#!/usr/bin/env bash
# Lab 08.02, extension: a zone evacuation on kind, steps 9a to 9k. Tier A (kind).
#
# What it shows. One control plane and two workers, the workers labelled as two
# zones by hand, since kind has no zones. A four-replica Service-backed
# Deployment spread over the zones with a hard topology spread constraint, a
# PodDisruptionBudget, and a Service with trafficDistribution PreferSameZone.
# Then one "zone" is cordoned and drained. (1) With the constraint's default
# nodeTaintsPolicy (Ignore) the drain does not finish: the replacement Pod stays
# Pending and the budget refuses the next eviction (deliberate). (2) With
# nodeTaintsPolicy Honor the drain finishes, the budget is respected, and a
# client in the surviving zone sees no failed request. (3) The surviving zone
# is filled until Pods stay Pending for lack of CPU: the N+1 arithmetic as a
# measurement (deliberate). (4) The zone is uncordoned and nothing moves back by
# itself. A rollout restart does not restore the spread, because the old Pods
# still count (deliberate); matchLabelKeys on the pod-template-hash does.
#
# What it creates. Its own kind cluster, p08-02-zones (one control plane, two
# workers), in its own kubeconfig file, so no cluster of yours is touched. It
# refuses to run if a cluster of that name exists, and checks that the kubectl
# context starts with kind-. In it: namespace p08-02-zones, labelled
# restricted, with a four-replica Deployment named catalog (a stand-in server
# with the Bookstore catalog's name and labels, and the spread stanza of
# chapter 04.02 over the zone key, not the catalog image), a ServiceAccount,
# two Services (one with PreferSameZone, one with no preference), a
# PodDisruptionBudget and one client Pod, all with the section 1 baseline
# except the NetworkPolicy. No NetworkPolicy is applied: the step measures
# scheduling and eviction, and no NetworkPolicy changes either; the
# default-deny pair is in chapter 02.06. The cluster is deleted at the end.
# Nothing here reaches a cloud account, and no cloud zone is involved: the
# zone names are labels you set.
#
# The cluster. etcd runs with unsafe-no-fsync: the cluster is disposable and a
# runner's disk is slow. Never set it on a cluster whose data you need. The
# Pod Security configuration is the one of cluster-restricted-default.yaml.
#
# Tools. kind and kubectl are downloaded at a pinned release and checked against
# the SHA-256 published beside it. The images are pinned by digest. docker, curl,
# jq, awk and sed come from the machine. The steps that fail on purpose are
# labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds.
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }
LET=(a b c d e f g h i j k l m n o p q r s t u v w x y z); STEP=0
step() { echo "## step 9${LET[$STEP]}: $1"; STEP=$((STEP+1)); }

CLUSTER=p08-02-zones
NS=p08-02-zones
KIND_V=v0.33.0 KUBECTL_V=v1.37.2
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
AGNHOST=registry.k8s.io/e2e-test-images/agnhost@sha256:bca0907778bb7505ffc553c3cc7ff58d0d532ba5529797546e080e931b25d062 # 2.68.0

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in jq curl awk sed; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project
# publishes beside its release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED_COMMAND DEST: download, then compare the
# file with the pin and the pin with what PUBLISHED_COMMAND prints. On a
# mismatch the file is removed and the script stops before the tool is used.
get() {
  curl -fsSL -o "$5" "$2" || { echo "$1: download failed"; rm -f "$5"; return 1; }
  local got pub; got=$(sha256_of "$5"); pub=$(eval "$4")
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then
    echo "$1: sha256 ${3:0:16}... matches the pin and the published value"
  else
    echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1
  fi
}

# ---- manifests -------------------------------------------------------------
# The section 1 baseline, as the Pod-level and container-level lines every
# workload below carries.
PODSEC='      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'
CTRSEC='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}'
TMPVOL='      volumes: [{name: tmp, emptyDir: {}}]'
# catalog_yaml REPLICAS CPU_REQUEST_MILLICORES TAINTS_POLICY_LINE: the
# Deployment. agnhost netexec answers /hostname with the Pod's name. The hard
# spread over the zone label is the catalog's scheduling stanza of chapter 04.02
# with the zone as the topology key.
catalog_yaml() { cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog, namespace: $NS}
spec:
  replicas: $1
  selector: {matchLabels: {app: catalog}}
  template:
    metadata: {labels: {app: catalog}}
    spec:
      serviceAccountName: catalog
$PODSEC
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
$3
          labelSelector: {matchLabels: {app: catalog}}
      containers:
        - name: app
          image: $AGNHOST
          args: [netexec, --http-port=8080, --udp-port=-1]
          ports: [{name: http, containerPort: 8080}]
          readinessProbe: {httpGet: {path: /hostname, port: http}, periodSeconds: 2}
          $CTRSEC
          resources: {requests: {cpu: ${2}m, memory: 24Mi}, limits: {memory: 64Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
$TMPVOL
EOF
}
# ready_count: how many catalog Pods are Ready.
ready_count() { kubectl -n $NS get deploy catalog -o jsonpath='{.status.readyReplicas}' 2>/dev/null; }
# free_cpu NODE: allocatable minus requested CPU, in millicores.
free_cpu() {
  kubectl get nodes,pods -A -o json | jq -r --arg n "$1" '
    def m: if endswith("m") then (rtrimstr("m")|tonumber) else (tonumber*1000) end;
    ([.items[] | select(.kind=="Node" and .metadata.name==$n) | .status.allocatable.cpu | m] | add) -
    ([.items[] | select(.kind=="Pod" and .spec.nodeName==$n) | .spec.containers[] | (.resources.requests.cpu // "0") | m] | add // 0)'
}

# =============================================================================
step 'the tools, each at a pinned release and checked against a published SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "curl -fsSL https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum | cut -d' ' -f1" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "curl -fsSL https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
chmod +x bin/kind bin/kubectl
echo
run <<'CMD'
kind version; kubectl version --client | head -1
CMD

step 'a kind cluster of its own: one control plane, two workers labelled as two zones, etcd without fsync'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2
  exit 2
fi
mkdir policies && cp "$PSA" policies/pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $work/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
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
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the cluster is disposable and the disk is slow.
              - name: unsafe-no-fsync
                value: "true"
  - role: worker
    image: $NODE_IMAGE
    labels: {topology.kubernetes.io/zone: zone-a}
  - role: worker
    image: $NODE_IMAGE
    labels: {topology.kubernetes.io/zone: zone-b}
YAML
t0=$SECONDS
have_cluster=1   # set before the create, so an interrupt during it still deletes the cluster
# The control plane can miss kubeadm's first deadline on a busy machine; the
# cluster is deleted and created again, up to three attempts, and each failure
# is shown.
run <<'CMD'
for try in 1 2 3; do
  kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1 && break
  echo "attempt $try failed: $(grep -m1 -E '^(ERROR|error)' kind.log | cut -c1-200)"
  kind delete cluster --name p08-02-zones >/dev/null 2>&1
done
grep -E 'Creating cluster|Set kubectl context' kind.log
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) echo "kubectl context: $ctx"; echo ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
echo "the cluster was ready after $((SECONDS-t0)) seconds"
echo
run <<'CMD'
kubectl get nodes -L topology.kubernetes.io/zone
kubectl version -o json | jq -r '.serverVersion.gitVersion'
CMD

step 'the workload: four replicas, a hard spread over the zones, a budget, two Services'
W1=$CLUSTER-worker W2=$CLUSTER-worker2
FREE1=$(free_cpu "$W1")
CPU=$(( FREE1 / 6 / 10 * 10 ))
export FREE1 CPU
run <<'CMD'
echo "free CPU on p08-02-zones-worker: ${FREE1}m; each catalog Pod requests ${CPU}m, one sixth of it"
CMD
cat >ns.yaml <<YAML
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
metadata: {name: catalog, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: $NS}
spec:
  selector: {app: catalog}
  ports: [{name: http, port: 80, targetPort: http}]
  trafficDistribution: PreferSameZone
---
apiVersion: v1
kind: Service
metadata: {name: catalog-all, namespace: $NS}
spec:
  selector: {app: catalog}
  ports: [{name: http, port: 80, targetPort: http}]
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: catalog, namespace: $NS}
spec:
  maxUnavailable: 1
  selector: {matchLabels: {app: catalog}}
---
apiVersion: v1
kind: Pod
metadata: {name: client, namespace: $NS, labels: {app: client}}
spec:
  serviceAccountName: catalog
${PODSEC//      /  }
  nodeSelector: {topology.kubernetes.io/zone: zone-b}
  containers:
    - name: app
      image: $AGNHOST
      args: [pause]
      $CTRSEC
      resources: {requests: {cpu: 20m, memory: 24Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
catalog_yaml 4 "$CPU" '' > catalog.yaml
run <<'CMD'
kubectl apply -f ns.yaml -f catalog.yaml
kubectl -n p08-02-zones get deploy catalog -o jsonpath='{.spec.template.spec.topologySpreadConstraints}{"\n"}'
CMD
wait_until 240 sh -c "[ \"\$(kubectl -n $NS get deploy catalog -o jsonpath='{.status.readyReplicas}')\" = 4 ]"
kubectl -n $NS wait --for=condition=Ready pod/client --timeout=120s >/dev/null 2>&1
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
kubectl -n p08-02-zones get pdb catalog -o custom-columns=NAME:.metadata.name,MAX-UNAVAILABLE:.spec.maxUnavailable,ALLOWED:.status.disruptionsAllowed,HEALTHY:.status.currentHealthy
kubectl -n p08-02-zones get svc catalog -o jsonpath='trafficDistribution={.spec.trafficDistribution}{"\n"}'
CMD

step 'the capacity left, measured: what each zone asks for and what the other zone can take'
run <<'CMD'
kubectl get nodes,pods -A -o json | jq -r '
  def m: if endswith("m") then (rtrimstr("m")|tonumber) else (tonumber*1000) end;
  [.items[] | select(.kind=="Pod" and .spec.nodeName != null)] as $pods
  | .items[] | select(.kind=="Node" and (.metadata.labels | has("node-role.kubernetes.io/control-plane") | not))
  | .metadata.name as $n
  | ([$pods[] | select(.spec.nodeName==$n) | .spec.containers[] | (.resources.requests.cpu // "0") | m] | add) as $req
  | (.status.allocatable.cpu | m) as $alloc
  | "\(.metadata.labels["topology.kubernetes.io/zone"]) \($n | sub("^p08-02-zones-";"")) allocatable=\($alloc)m requested=\($req)m"'
CMD
ALLOC1=$(kubectl get node "$W1" -o json | jq -r '.status.allocatable.cpu | if endswith("m") then (rtrimstr("m")|tonumber) else (tonumber*1000) end')
REQ1=$((ALLOC1 - $(free_cpu "$W1"))); REQ2=$((ALLOC1 - $(free_cpu "$W2")))
export ALLOC1 REQ1 REQ2
# The two workers have the same allocatable CPU on this machine (both see the
# runner's CPUs), so one figure stands for both.
run <<'CMD'
awk -v alloc="$ALLOC1" -v a="$REQ1" -v b="$REQ2" -v z=2 -v cpu="$CPU" 'BEGIN {
  printf "zone-a asks for %dm and zone-b for %dm of %dm each (%.0f%% and %.0f%%)\n", a, b, alloc, 100*a/alloc, 100*b/alloc
  printf "losing zone-a puts its 2 Pods (%dm) on zone-b: %dm of %dm, %.0f%%\n", 2*cpu, b+2*cpu, alloc, 100*(b+2*cpu)/alloc
  printf "with %d zones, each zone may be filled to (%d-1)/%d = %.0f%% before a zone loss no longer fits\n", z, z, z, 100*(z-1)/z
}'
CMD

step 'evacuate zone-a with the constraint as written: the drain does not finish (deliberate)'
run <<'CMD'
kubectl cordon p08-02-zones-worker
kubectl drain p08-02-zones-worker --ignore-daemonsets --delete-emptydir-data --timeout=45s 2>&1 | awk '!seen[$0]++'
CMD
sleep 5
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
kubectl -n p08-02-zones get events --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}' | sed 's/ preemption:.*//'
kubectl -n p08-02-zones get pdb catalog -o custom-columns=NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed,HEALTHY:.status.currentHealthy
kubectl get node p08-02-zones-worker -o jsonpath='{range .spec.taints[*]}{.key}={.effect}{"\n"}{end}'
CMD

step 'the fix: nodeTaintsPolicy Honor, so a node the Pod cannot use stops counting as an empty zone'
run <<'CMD'
kubectl uncordon p08-02-zones-worker
kubectl -n p08-02-zones patch deployment catalog --type=json -p '[{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/nodeTaintsPolicy","value":"Honor"}]'
kubectl -n p08-02-zones rollout status deployment/catalog --timeout=240s | awk '!seen[$0]++'
CMD
wait_until 120 sh -c "[ \"\$(kubectl -n $NS get pods -l app=catalog --no-headers | wc -l)\" = 4 ]"
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
CMD

step 'evacuate zone-a again, with a client in zone-b sending requests the whole time'
# 150 rounds, one every 0.3 seconds, from the client Pod in zone-b: one request
# to catalog (PreferSameZone) and one to catalog-all (no preference, so half of
# them reach zone-a). The status code of each is written to a file; the drain
# runs in the meantime.
run <<'CMD'
kubectl -n p08-02-zones exec client -- sh -c 'for i in $(seq 150); do for s in catalog catalog-all; do echo "$s $(curl -s -m 2 -o /dev/null -w "%{http_code}" http://$s/hostname)"; done; sleep 0.3; done' > probe.txt 2>&1 &
sleep 3
kubectl cordon p08-02-zones-worker
kubectl drain p08-02-zones-worker --ignore-daemonsets --delete-emptydir-data --timeout=120s 2>&1 | awk '!seen[$0]++'
CMD
wait   # the probe loop
run <<'CMD'
sort probe.txt | uniq -c
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
kubectl -n p08-02-zones get pdb catalog -o custom-columns=NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed,HEALTHY:.status.currentHealthy
kubectl -n p08-02-zones get endpointslice -l kubernetes.io/service-name=catalog -o json | jq -r '.items[] | select(.addressType=="IPv4") | .endpoints[] | "\(.nodeName|sub("^p08-02-zones-";"")) zone=\(.zone) hints=\(.hints // "none" | tojson)"' | sort
CMD

step 'the surviving zone at its limit: scale to eight replicas (deliberate)'
run <<'CMD'
kubectl -n p08-02-zones scale deployment/catalog --replicas=8
CMD
sleep 20
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
kubectl -n p08-02-zones get events --field-selector reason=FailedScheduling --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].message}{"\n"}' | sed 's/ preemption:.*//'
CMD
run <<'CMD'
kubectl -n p08-02-zones scale deployment/catalog --replicas=4
CMD
wait_until 120 sh -c "[ \"\$(kubectl -n $NS get pods -l app=catalog --no-headers | wc -l)\" = 4 ]"

step 'bring zone-a back: nothing moves by itself'
run <<'CMD'
kubectl uncordon p08-02-zones-worker
CMD
sleep 10
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
CMD

step 'a rollout restart does not restore the spread, because the old Pods still count (deliberate); matchLabelKeys does'
run <<'CMD'
kubectl -n p08-02-zones rollout restart deployment/catalog
kubectl -n p08-02-zones rollout status deployment/catalog --timeout=240s | awk '!seen[$0]++'
CMD
wait_until 120 sh -c "[ \"\$(kubectl -n $NS get pods -l app=catalog --no-headers | wc -l)\" = 4 ]"
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
CMD
run <<'CMD'
kubectl -n p08-02-zones patch deployment catalog --type=json -p '[{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/matchLabelKeys","value":["pod-template-hash"]}]'
kubectl -n p08-02-zones rollout status deployment/catalog --timeout=240s | awk '!seen[$0]++'
CMD
wait_until 120 sh -c "[ \"\$(kubectl -n $NS get pods -l app=catalog --no-headers | wc -l)\" = 4 ]"
run <<'CMD'
kubectl -n p08-02-zones get pods -l app=catalog -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.status.phase}{"\n"}{end}' | sed 's/^p08-02-zones-//' | sort | uniq -c
kubectl -n p08-02-zones get pdb catalog -o custom-columns=NAME:.metadata.name,ALLOWED:.status.disruptionsAllowed,HEALTHY:.status.currentHealthy
CMD

step 'the footprint, then the cluster is deleted'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' p08-02-zones-control-plane p08-02-zones-worker p08-02-zones-worker2
cat /proc/pressure/memory
CMD
run <<'CMD'
kind delete cluster --name p08-02-zones
CMD
have_cluster=0
echo "## done"
