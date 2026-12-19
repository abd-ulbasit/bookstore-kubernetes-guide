#!/usr/bin/env bash
# Chapter 19.08: clusters as objects, Cluster API and ClusterClass. Tier A.
#
# The script makes one kind cluster of its own, p19-08-mgmt, and turns it into
# a Cluster API management cluster with clusterctl. The Docker provider
# (CAPD, the "Dev" kinds in v1.15) then builds a workload cluster out of
# containers on the same Docker engine: one control plane Machine and one
# worker Machine from a ClusterClass, plus the API server load balancer.
# It uses a kubeconfig of its own that holds only that cluster, checks that the
# context is kind-p19-08-mgmt before it writes anything, and reaches no cloud.
# Lab clusters are disposable, so the management cluster's kubeadm patch sets
# etcd's unsafe-no-fsync: do not copy that flag to a cluster you care about. The
# management cluster keeps the PodSecurity admission config of
# examples/security-lab/kind/cluster-restricted-default.yaml.
#
# What it shows, in order: the management cluster and what clusterctl init
# installs (every image pinned by digest, one namespace privileged); a
# ClusterClass and a Cluster that uses it; the workload cluster's kubeconfig
# from its Secret and a CNI; the class's Pod Security default refusing a
# privileged Pod; a version bump made by editing one field (control plane
# first, then the worker with maxSurge 0); a MachineHealthCheck replacing a
# worker whose container was stopped; cluster-autoscaler's clusterapi provider
# scaling the MachineDeployment from 1 to 2 for a Pending Pod and back;
# clusterctl move to a directory, and its refusal while a Machine is
# provisioning; and the memory the containers used, sampled every few seconds.
#
# It creates: the kind cluster p19-08-mgmt, the workload cluster's containers
# (named p19-08-wl...), namespaces p19-08-clusters and p19-08-autoscaler in the
# management cluster and p19-08-demo in the workload cluster (all labelled
# restricted), and a temporary directory. The providers' own namespaces
# (capi-system, capd-system and the others) come from their manifests;
# capd-system is privileged because the Docker provider mounts the Docker
# socket. It deletes everything on exit. Tools are downloaded at pinned releases
# and checked against the SHA-256 that GitHub publishes for each release asset:
# clusterctl and the provider manifests v1.15.1, cert-manager v1.21.3. Every
# third-party image is pinned by digest, or carried by a digest-pinned image:
# the kindnet image is not pulled, the digest-pinned node image holds it. The
# autoscaler reaches the workload cluster with a ServiceAccount token of its
# own, never the admin kubeconfig. Needs docker (a local engine), kind,
# kubectl, jq, curl and about 4.6 GiB of free memory (twice the measured peak,
# as headroom for the host).
set +e

MGMT=p19-08-mgmt
WL=p19-08-wl
NS=p19-08-clusters
NS_AS=p19-08-autoscaler
NS_DEMO=p19-08-demo
FROM_V=v1.36.4 TO_V=v1.37.0
CAPI_V=v1.15.1
CERT_V=v1.21.3
REL=https://github.com/kubernetes-sigs/cluster-api/releases/download/$CAPI_V
# The Kubernetes 1.37.0 node image kind v0.33.0 publishes, pinned by digest.
# CAPD picks the workload nodes' images for $FROM_V and $TO_V from its own
# table for kind v0.33, which pins the same digests.
MGMT_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# registry.k8s.io/pause:3.10 and cluster-autoscaler v1.37.0, by index digest.
PAUSE=registry.k8s.io/pause:3.10@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a
CA_IMAGE=registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0@sha256:bad6629616b9544dc5e358ee030f6d1d4047192e484d2e15bffb0c9fcd90b949
# kindest/haproxy:v20230606-42a2262b, the load balancer image CAPD v1.15.1 uses.
HAPROXY_TAG=v20230606-42a2262b@sha256:001a06433666046dea44567c7d7c6adfc2ac0edb556576f6da507ff0b0f063d3

# Read commands from stdin. A command ends at the first line where the text so
# far is complete shell (a trailing backslash continues it). Each command is
# printed as "$ command", run in this shell, and followed by its output, with
# IPv4 addresses masked (127.0.0.1 and 0.0.0.0 stay).
run() {
  local line acc="" out="$work/.out"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$acc" ] && [ -z "$line" ] && continue
    acc=${acc:+$acc$'\n'}$line
    case $line in *\\) continue ;; esac
    bash -n <<<"$acc" 2>/dev/null || continue
    printf '$ %s\n' "$acc"
    eval "$acc" </dev/null >"$out" 2>&1
    sed -E 's/\b(127\.0\.0\.1|0\.0\.0\.0)\b/@@\1/g; s/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<ip>/g; s/@@//g' "$out"
    acc=""
  done
  echo
}
# wait_for 'command' N [SECONDS]: poll the command every SECONDS (default 5)
# N times.
wait_for() { local i; for i in $(seq 1 "$2"); do eval "$1" >/dev/null 2>&1 && return 0; sleep "${3:-5}"; done; return 1; }
# wk: kubectl against the workload cluster.
wk() { kubectl --kubeconfig "$work/wl.kubeconfig" --request-timeout=30s "$@"; }
context_check() {
  local ctx; ctx=$(kubectl config current-context 2>/dev/null)
  case "$ctx" in kind-"$MGMT") echo "kubectl context: $ctx"; echo ;;
    *) echo "refusing to run: kubectl context '$ctx' is not the kind-$MGMT cluster" >&2; exit 2 ;; esac
}
# One line per Machine: short name, version and phase, sorted.
machine_snap() {
  kubectl -n "$NS" get machines -o json | jq -r '[.items[] | (.metadata.name | sub("^p19-08-wl-"; "")) + " " + .spec.version + " " + (.status.phase // "?")] | sort | join(" | ")'
}
# timeline SNAPSHOT_FUNCTION SECONDS 'test': print the snapshot whenever it
# changes until the test passes or the time is up. The clock starts when the
# function is called, or at the value of TL_T0 (a $SECONDS reading) when the
# caller set it; TL_T0 is cleared after use.
timeline() {
  local t0=${TL_T0:-$SECONDS} last="" cur
  unset TL_T0
  while [ $((SECONDS - t0)) -lt "$2" ]; do
    cur=$($1)
    [ "$cur" != "$last" ] && { printf '+%ss %s\n' "$((SECONDS - t0))" "$cur"; last=$cur; }
    eval "$3" >/dev/null 2>&1 && { echo "done after $((SECONDS - t0))s"; return 0; }
    sleep 4
  done
  echo "not done after $2 seconds"; return 1
}
# machine_replaced: two Machines, both Running, and the stopped one is gone.
machine_replaced() {
  kubectl -n "$NS" get machines -o json | jq -e --arg old "$OLD" '(.items | length) == 2 and all(.items[]; .metadata.name != $old and .status.phase == "Running")'
}
machines_ok() { # machines_ok COUNT VERSION: all Machines Running at VERSION, none deleting
  kubectl -n "$NS" get machines -o json | jq -e --argjson n "$1" --arg v "$2" '(.items | length) == $n and all(.items[]; .spec.version == $v and .status.phase == "Running" and .metadata.deletionTimestamp == null)'
}
# Memory of every container this lab made, in MiB, from docker stats.
mem_total_mib() {
  docker stats --no-stream --format '{{.MemUsage}}' $(docker ps --format '{{.Names}}' | grep '^p19-08-') 2>/dev/null |
    awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/, "", v); v*=1024} else if (v ~ /MiB$/) sub(/MiB/, "", v); else if (v ~ /KiB$/) {sub(/KiB/, "", v); v/=1024} else v=0; s+=v} END {printf "%d\n", s}'
}
sampler() {
  local m n q
  while :; do
    m=$(mem_total_mib); n=$(docker ps --format '{{.Names}}' | grep -c '^p19-08-')
    q=$(awk '/^some/ {sub("avg10=", "", $2); print $2}' /proc/pressure/memory 2>/dev/null)
    echo "$(date +%s) ${m:-0} ${n:-0} ${q:-0}" >>"$work/mem.log"
    sleep 2
  done
}
phase() { echo "phase $1" >>"$work/mem.log"; }
peaks() {
  awk '$1 == "phase" {p = $2; order[++k] = p; next}
       NF == 4 {n[p]++; if ($2 + 0 > m[p] + 0) m[p] = $2; if ($3 + 0 > c[p] + 0) c[p] = $3; if (n[p] == 1 || $4 + 0 > q[p] + 0) q[p] = $4; if ($2 + 0 > mm + 0) mm = $2}
       END {for (i = 1; i <= k; i++) {p = order[i]; if (n[p]) printf "%-13s peak %5d MiB in %d containers, memory pressure some avg10 max %s\n", p, m[p], c[p], q[p]}
            printf "%-13s peak %5d MiB\n", "whole run", mm}' "$work/mem.log"
}
footprint() {
  docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $(docker ps --format '{{.Names}}' | grep '^p19-08-')
  echo "total: $(mem_total_mib) MiB in $(docker ps --format '{{.Names}}' | grep -c '^p19-08-') containers"
  if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
}

# nodes_ready_wait: both workload Nodes Ready (up to five minutes), so the
# kubectl get nodes that follows shows the end state, not a Node still joining.
nodes_ready_wait() {
  wait_for "wk get nodes --no-headers | awk '\$2 == \"Ready\"' | wc -l | grep -qx 2" 60 5 || echo "the two Nodes were not both Ready after 300 seconds" >&2
}
# class_ready: the ClusterClass has reconciled (references and variables valid).
class_ready() {
  kubectl -n "$NS" get clusterclass p19-08-class -o json | jq -e '[.status.conditions[]? | select((.type == "VariablesReady" or .type == "RefVersionsUpToDate") and .status == "True")] | length == 2'
}
# abort MESSAGE: print what the Cluster API objects say, then stop (the
# cleanup trap runs).
abort() {
  echo "stopping: $1" >&2
  kubectl -n "$NS" get clusterclass,cluster,machines 2>&1 | tail -12
  kubectl -n "$NS" get cluster "$WL" -o json 2>/dev/null | jq -r '.status.conditions[]? | select(.status != "True") | .type + ": " + (.message // "")' | cut -c1-300
  kubectl -n capi-system logs deployment/capi-controller-manager --tail=12 2>&1 | cut -c1-250
  exit 1
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA=$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kind kubectl jq curl; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
# Refuse before anything is made and before the cleanup trap exists, so a
# refusal never deletes what it found.
if kind get clusters 2>/dev/null | grep -qx "$MGMT" || docker ps -a --format '{{.Names}}' | grep -q '^p19-08-'; then
  echo "refusing to run: $MGMT or a p19-08-* container already exists" >&2; exit 2
fi
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) CTL=clusterctl-linux-amd64 CTL_SHA=861c8f60bf400fe1a809ea055cbeff8684d842675df43146d540b15cf4c8591b ;;
  Linux-aarch64|Linux-arm64) CTL=clusterctl-linux-arm64 CTL_SHA=a2aa6ce6303bfca67f9e1e93e14c7f700df25203493d5dc37345df39ce505ade ;;
  Darwin-arm64) CTL=clusterctl-darwin-arm64 CTL_SHA=4338136e22724a0659956865425fdcddf438378340012e647fc3617c9db5c0fa ;;
  Darwin-x86_64) CTL=clusterctl-darwin-amd64 CTL_SHA=a85bf2e81c46804755474026de63b433bc9df7978bd68b13545b5fbcded6fa5a ;;
  *) echo "no pinned clusterctl for $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac
SHA="sha256sum"; command -v sha256sum >/dev/null 2>&1 || SHA="shasum -a 256"

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
export KUBECONFIG=$work/mgmt.kubeconfig
export CLUSTERCTL_DISABLE_VERSIONCHECK=true
export XDG_CONFIG_HOME=$work/xdg
SAMPLER=""
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  if kind get clusters 2>/dev/null | grep -qx "$MGMT"; then
    kubectl -n "$NS" delete cluster "$WL" --ignore-not-found --wait=true --timeout=300s >/dev/null 2>&1
  fi
  docker ps -aq --filter "name=^$WL" | xargs -r docker rm -f >/dev/null 2>&1
  kind delete cluster --name "$MGMT" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# fetch URL SHA256 FILE: download, then check the SHA-256 GitHub publishes.
# A file that fails either step is deleted, so nothing later can use it.
fetch() {
  mkdir -p "$(dirname "$3")"
  curl -fsSL --retry 3 -o "$3" "$1" || { echo "download failed: $1" >&2; rm -f "$3"; return 1; }
  echo "$2  $3" | $SHA -c - >/dev/null 2>&1 || { echo "checksum mismatch: $3" >&2; rm -f "$3"; return 1; }
  echo "verified $(basename "$3") sha256:${2:0:12}"
}
# provider_file DIR FILE SHA: one provider's components file or metadata.yaml.
provider_file() { fetch "$REL/$2" "$3" "overrides/$1/$CAPI_V/$2"; }

# The kind config of the management cluster.
cat >mgmt-kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $MGMT
nodes:
  - role: control-plane
    image: $MGMT_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
      # The Docker provider's controller drives the host's Docker engine through this socket.
      - hostPath: /var/run/docker.sock
        containerPath: /var/run/docker.sock
    kubeadmConfigPatches:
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
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
YAML

# The templates first, so the ClusterClass's first reconcile finds every one it
# names, then the ClusterClass: how every cluster of this class is built. It is
# the upstream quick-start class (cluster-api v1.15.1,
# clusterclass-quick-start.yaml) cut down to what the lab needs: no MachinePool,
# no docker.sock mount into the workload nodes, the load balancer image pinned
# by digest, and a Pod Security default that is a required variable limited to
# baseline and restricted, so a Cluster that forgets it, or asks for
# privileged, is refused.
cat >class.yaml <<YAML
apiVersion: infrastructure.cluster.x-k8s.io/v1beta2
kind: DevClusterTemplate
metadata: {name: p19-08-cluster, namespace: $NS}
spec:
  template:
    spec:
      backend:
        docker:
          loadBalancer:
            imageTag: $HAPROXY_TAG
---
apiVersion: controlplane.cluster.x-k8s.io/v1beta2
kind: KubeadmControlPlaneTemplate
metadata: {name: p19-08-control-plane, namespace: $NS}
spec:
  template:
    spec:
      kubeadmConfigSpec:
        clusterConfiguration:
          apiServer:
            certSANs: [localhost, 127.0.0.1, 0.0.0.0]
        initConfiguration:
          nodeRegistration:
            kubeletExtraArgs: [{name: eviction-hard, value: "nodefs.available<0%,nodefs.inodesFree<0%,imagefs.available<0%"}]
        joinConfiguration:
          nodeRegistration:
            kubeletExtraArgs: [{name: eviction-hard, value: "nodefs.available<0%,nodefs.inodesFree<0%,imagefs.available<0%"}]
---
apiVersion: infrastructure.cluster.x-k8s.io/v1beta2
kind: DevMachineTemplate
metadata: {name: p19-08-control-plane, namespace: $NS}
spec: {template: {spec: {backend: {docker: {}}}}}
---
apiVersion: infrastructure.cluster.x-k8s.io/v1beta2
kind: DevMachineTemplate
metadata: {name: p19-08-worker, namespace: $NS}
spec: {template: {spec: {backend: {docker: {}}}}}
---
apiVersion: bootstrap.cluster.x-k8s.io/v1beta2
kind: KubeadmConfigTemplate
metadata: {name: p19-08-worker, namespace: $NS}
spec:
  template:
    spec:
      joinConfiguration:
        nodeRegistration:
          kubeletExtraArgs: [{name: eviction-hard, value: "nodefs.available<0%,nodefs.inodesFree<0%,imagefs.available<0%"}]
---
apiVersion: cluster.x-k8s.io/v1beta2
kind: ClusterClass
metadata:
  name: p19-08-class
  namespace: $NS
spec:
  controlPlane:
    templateRef: {apiVersion: controlplane.cluster.x-k8s.io/v1beta2, kind: KubeadmControlPlaneTemplate, name: p19-08-control-plane}
    machineInfrastructure:
      templateRef: {apiVersion: infrastructure.cluster.x-k8s.io/v1beta2, kind: DevMachineTemplate, name: p19-08-control-plane}
    healthCheck:
      checks:
        unhealthyNodeConditions:
          - {type: Ready, status: Unknown, timeoutSeconds: 300}
          - {type: Ready, status: "False", timeoutSeconds: 300}
  infrastructure:
    templateRef: {apiVersion: infrastructure.cluster.x-k8s.io/v1beta2, kind: DevClusterTemplate, name: p19-08-cluster}
  workers:
    machineDeployments:
      - class: default-worker
        bootstrap:
          templateRef: {apiVersion: bootstrap.cluster.x-k8s.io/v1beta2, kind: KubeadmConfigTemplate, name: p19-08-worker}
        infrastructure:
          templateRef: {apiVersion: infrastructure.cluster.x-k8s.io/v1beta2, kind: DevMachineTemplate, name: p19-08-worker}
        healthCheck:
          checks:
            unhealthyNodeConditions:
              - {type: Ready, status: Unknown, timeoutSeconds: 300}
              - {type: Ready, status: "False", timeoutSeconds: 300}
  variables:
    - name: podSecurityStandard
      required: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            enforce: {type: string, enum: [baseline, restricted], default: restricted}
            audit: {type: string, enum: [baseline, restricted], default: restricted}
            warn: {type: string, enum: [baseline, restricted], default: restricted}
  patches:
    - name: podSecurityStandard
      description: Pod Security admission defaults for the workload cluster's API server.
      definitions:
        - selector:
            apiVersion: controlplane.cluster.x-k8s.io/v1beta2
            kind: KubeadmControlPlaneTemplate
            matchResources: {controlPlane: true}
          jsonPatches:
            - op: add
              path: /spec/template/spec/kubeadmConfigSpec/clusterConfiguration/apiServer/extraArgs
              value: [{name: admission-control-config-file, value: /etc/kubernetes/kube-apiserver-admission-pss.yaml}]
            - op: add
              path: /spec/template/spec/kubeadmConfigSpec/clusterConfiguration/apiServer/extraVolumes
              value:
                - {name: admission-pss, hostPath: /etc/kubernetes/kube-apiserver-admission-pss.yaml, mountPath: /etc/kubernetes/kube-apiserver-admission-pss.yaml, readOnly: true, pathType: File}
            - op: add
              path: /spec/template/spec/kubeadmConfigSpec/files
              valueFrom:
                template: |
                  - path: /etc/kubernetes/kube-apiserver-admission-pss.yaml
                    content: |
                      apiVersion: apiserver.config.k8s.io/v1
                      kind: AdmissionConfiguration
                      plugins:
                        - name: PodSecurity
                          configuration:
                            apiVersion: pod-security.admission.config.k8s.io/v1
                            kind: PodSecurityConfiguration
                            defaults:
                              enforce: "{{ .podSecurityStandard.enforce }}"
                              enforce-version: latest
                              audit: "{{ .podSecurityStandard.audit }}"
                              audit-version: latest
                              warn: "{{ .podSecurityStandard.warn }}"
                              warn-version: latest
                            exemptions: {usernames: [], runtimeClasses: [], namespaces: [kube-system]}
YAML

# The Cluster: one control plane Machine and one worker Machine of the class.
cat >cluster.yaml <<YAML
apiVersion: cluster.x-k8s.io/v1beta2
kind: Cluster
metadata:
  name: $WL
  namespace: $NS
spec:
  clusterNetwork:
    services:
      cidrBlocks: ["10.128.0.0/12"]
    pods:
      cidrBlocks: ["192.168.0.0/16"]
    serviceDomain: cluster.local
  topology:
    classRef:
      name: p19-08-class
    version: $FROM_V
    variables:
      - name: podSecurityStandard
        value: {enforce: restricted, audit: restricted, warn: restricted}
    controlPlane:
      replicas: 1
    workers:
      machineDeployments:
        - class: default-worker
          name: md-0
          replicas: 1
YAML

phase start
sampler & SAMPLER=$!
echo '## part 1: the management cluster'
echo '## step 1: the tools, each checked against the published SHA-256'
run <<CMD
fetch "$REL/$CTL" "$CTL_SHA" bin/clusterctl && chmod +x bin/clusterctl && clusterctl version -o short
provider_file cluster-api core-components.yaml 5e071a7813d8243614c34ff5d060d95b844edc20703b356696d175350c488966
provider_file bootstrap-kubeadm bootstrap-components.yaml 5a8fc5d650ade99232f05e8613652dd3c49880328e86bcd4c986dd8196487d3d
provider_file control-plane-kubeadm control-plane-components.yaml 9967f212812a55d444c3109e7ab44bb8649c06dc77236ba061c59840e74d09b1
provider_file infrastructure-docker infrastructure-components-development.yaml 2db37d8180d3fb7943576af4c44b0350c3cb09ec5bc5aaf4288f1112801facc2
for p in cluster-api bootstrap-kubeadm control-plane-kubeadm infrastructure-docker; do provider_file \$p metadata.yaml 82a36f78f0e16b547b23de41e2bceb0e8349de5188ec9eb5f7780b5d8cb5177d; done | sort | uniq -c
fetch https://github.com/cert-manager/cert-manager/releases/download/$CERT_V/cert-manager.yaml c04a51295adda2b1a775146751f973e787190778c7f35180861d9678876e5c74 overrides/cert-manager/$CERT_V/cert-manager.yaml
kind version; kubectl version --client | head -1; docker version --format 'Docker engine {{.Server.Version}}'; jq --version
CMD
# Silent gate: fetch runs inside the block above under set +e and deletes a
# file that fails its SHA-256 check. Stop here if clusterctl, a provider file or
# cert-manager is missing, before clusterctl init reads the overrides folder.
for f in bin/clusterctl \
  overrides/cluster-api/$CAPI_V/core-components.yaml \
  overrides/bootstrap-kubeadm/$CAPI_V/bootstrap-components.yaml \
  overrides/control-plane-kubeadm/$CAPI_V/control-plane-components.yaml \
  overrides/infrastructure-docker/$CAPI_V/infrastructure-components-development.yaml \
  overrides/{cluster-api,bootstrap-kubeadm,control-plane-kubeadm,infrastructure-docker}/$CAPI_V/metadata.yaml \
  overrides/cert-manager/$CERT_V/cert-manager.yaml; do
  [ -s "$f" ] || { echo "$f is missing or failed its SHA-256 check; stopping" >&2; exit 2; }
done

echo '## step 2: a one-node kind cluster that owns the Docker socket mount'
run <<CMD
grep -n -B1 -A1 'docker.sock\|unsafe-no-fsync' mgmt-kind.yaml
kind create cluster --config mgmt-kind.yaml --kubeconfig "\$KUBECONFIG" --wait 180s 2>&1 | grep -v '^ *$' | tail -3
CMD
context_check
phase init

echo '## step 3: clusterctl init with the providers pinned to v1.15.1 and every image to a digest'
# The images: block turns a tag into tag@digest, so the manifest's image reads
# registry/name:tag@sha256:... The overrides folder holds the verified
# manifests.
cat >clusterctl.yaml <<YAML
overridesFolder: $work/overrides
cert-manager:
  url: $work/overrides/cert-manager/$CERT_V/cert-manager.yaml
  version: $CERT_V
images:
  cluster-api:
    tag: $CAPI_V@sha256:ce29836df2f118b7f5662fe3774aaec63dd247a0bf949a8c14e3ee4f0a8d2a23
  bootstrap-kubeadm:
    tag: $CAPI_V@sha256:1fc575e7c4fe13800b192ea6f20c5dd957473e6a977a509a6d4833dffa9fcd30
  control-plane-kubeadm:
    tag: $CAPI_V@sha256:84959598f053d479789d7c3b21ce3f16d8bd1730c4f74f5a8289bfba73cc43e2
  infrastructure-docker:
    tag: $CAPI_V@sha256:936ff90df1907450aa9be1e402177e1de88f0b9203eba72ae5b63efb515bf749
  cert-manager/cert-manager-cainjector:
    tag: $CERT_V@sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f
  cert-manager/cert-manager-controller:
    tag: $CERT_V@sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc
  cert-manager/cert-manager-webhook:
    tag: $CERT_V@sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458
YAML
run <<CMD
clusterctl init --config clusterctl.yaml --core cluster-api:$CAPI_V --bootstrap kubeadm:$CAPI_V --control-plane kubeadm:$CAPI_V --infrastructure docker:$CAPI_V --wait-providers
CMD

echo '## step 4: what init installed, and the one namespace that needs privileged'
# capd-system arrives labelled privileged at all three modes. The Docker
# provider's Pod is privileged and mounts the Docker socket; the label stays
# at privileged for enforce only, and audit and warn go back to restricted. The
# other four namespaces run under the cluster-wide restricted default already;
# the labels make that explicit, so the namespaces keep it if the default moves.
run <<'CMD'
kubectl get ns -L pod-security.kubernetes.io/enforce | grep -E '^(NAME|cert-manager|capi|capd)'
kubectl label ns capd-system pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite
kubectl label ns capi-system capi-kubeadm-bootstrap-system capi-kubeadm-control-plane-system cert-manager pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite
kubectl get ns -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/audit,pod-security.kubernetes.io/warn | grep -E '^(NAME|cert-manager|capi|capd)'
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.spec.containers[*].image}{"\n"}{end}' | grep -E '^(cert-manager|capi|capd)' | sed -E 's#sha256:([0-9a-f]{12})[0-9a-f]*#sha256:\1...#'
kubectl get crd -o name | grep -c 'cluster.x-k8s.io'
kubectl get crd -o name | grep -cE '/[a-z]+\.cluster\.x-k8s\.io$'
kubectl api-resources --api-group=cluster.x-k8s.io --no-headers | awk '{print $1}' | tr '\n' ' '; echo
CMD

echo '## part 2: a workload cluster from a ClusterClass'
echo '## step 5: the namespace, then the ClusterClass and the templates it refers to'
run <<'CMD'
kubectl create namespace p19-08-clusters
kubectl label namespace p19-08-clusters pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl apply -f class.yaml
CMD
wait_for class_ready 60 2 || abort "the ClusterClass did not reconcile"
run <<'CMD'
kubectl -n p19-08-clusters get clusterclass,kubeadmcontrolplanetemplate,devclustertemplate,devmachinetemplate,kubeadmconfigtemplate
CMD

echo '## step 6: a Cluster that forgets the variable, and one that asks for privileged, are refused (deliberate), then the real one'
phase workload-up
awk '/^    variables:/ {skip = 1; next} /^    controlPlane:/ {skip = 0} !skip' cluster.yaml >cluster-no-variable.yaml
sed 's/value: {enforce: restricted/value: {enforce: privileged/' cluster.yaml >cluster-privileged.yaml
run <<'CMD'
kubectl apply --dry-run=server -f cluster-no-variable.yaml
kubectl apply --dry-run=server -f cluster-privileged.yaml
kubectl apply -f cluster.yaml
CMD
T0=$SECONDS
wait_for "kubectl -n $NS get cluster $WL -o json | jq -e '.status.conditions[]? | select(.type == \"ControlPlaneAvailable\" and .status == \"True\")'" 90 5 || abort "the control plane did not become available"
echo "control plane available after $((SECONDS - T0))s"
run <<'CMD'
clusterctl describe cluster p19-08-wl -n p19-08-clusters | cut -c1-140 | sed 's/ *$//'
kubectl -n p19-08-clusters get cluster,kubeadmcontrolplane,machinedeployment,machineset,machine
kubectl -n p19-08-clusters get devcluster,devmachine
docker ps --format '{{.Image}} {{.Names}}' | grep -E 'p19-08-wl' | sed -E 's#@sha256:([0-9a-f]{12})[0-9a-f]*#@sha256:\1...#; s#p19-08-wl-(md-0-)?[a-z0-9]{5}(-[a-z0-9]{5})+#<machine>#'
CMD

echo '## step 7: the kubeconfig is a Secret; the nodes wait for a CNI'
run <<'CMD'
kubectl -n p19-08-clusters get secrets -o custom-columns=NAME:.metadata.name,TYPE:.type | grep -E '^(NAME|p19-08-wl-(kubeconfig|ca|etcd|sa|proxy) )'
(umask 077; clusterctl get kubeconfig p19-08-wl -n p19-08-clusters > wl.kubeconfig)
kubectl --kubeconfig wl.kubeconfig config view --minify -o jsonpath='{.clusters[0].cluster.server}{"\n"}'
CMD
# From a machine that cannot route to the load balancer's Docker address (Docker
# Desktop, Colima), kind get kubeconfig gives the published port instead.
if ! wk get --raw /readyz >/dev/null 2>&1; then
  echo "the Secret's address is not reachable from here; using kind get kubeconfig"
  kind get kubeconfig --name "$WL" >wl.kubeconfig
fi
wait_for "wk get nodes --no-headers | grep -c . | grep -qx 2" 60 5 || abort "the workload cluster did not show two nodes"
run <<'CMD'
wk get nodes
wk auth whoami
CMD

echo '## step 8: a CNI, taken from the node image that already carries it'
run <<'CMD'
CP=$(kubectl -n p19-08-clusters get machines -l cluster.x-k8s.io/control-plane -o jsonpath='{.items[0].metadata.name}')
docker exec "$CP" cat /kind/manifests/default-cni.yaml | sed 's#{{ .PodSubnet }}#192.168.0.0/16#' >kindnet.yaml
grep -nE 'image:|hostNetwork|privileged|add:' kindnet.yaml
wk apply -f kindnet.yaml
CMD
wait_for "wk get nodes --no-headers | awk '\$2 != \"Ready\"' | wc -l | grep -qx 0" 60 5 || abort "the nodes did not become Ready after the CNI"
run <<'CMD'
wk get nodes
wk -n kube-system get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{5}( |$)/-xxxxx\1/' | sort
CMD

echo '## step 9: the class sets the workload cluster'"'"'s Pod Security default (a deliberate refusal)'
cat >privileged-pod.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: privileged-demo
  namespace: default
spec:
  automountServiceAccountToken: false
  containers:
    - name: app
      image: $PAUSE
      securityContext:
        privileged: true
YAML
run <<'CMD'
wk apply -f privileged-pod.yaml
CMD

echo '## step 10: memory with the management cluster and the workload cluster up'
run <<'CMD'
footprint
CMD

echo '## part 3: a Kubernetes version bump through the topology'
echo "## step 11: change spec.topology.version from $FROM_V to $TO_V, and the worker rollout to maxSurge 0"
phase version-bump
run <<CMD
kubectl -n $NS patch cluster $WL --type json -p '[{"op":"replace","path":"/spec/topology/version","value":"$TO_V"},{"op":"add","path":"/spec/topology/workers/machineDeployments/0/rollout","value":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":0,"maxUnavailable":1}}}}]'
timeline machine_snap 1500 'machines_ok 2 $TO_V'
CMD
nodes_ready_wait
run <<'CMD'
kubectl -n p19-08-clusters get machines
kubectl -n p19-08-clusters get kubeadmcontrolplane -o custom-columns=NAME:.metadata.name,VERSION:.spec.version,REPLICAS:.status.replicas,UPDATED:.status.upToDateReplicas,MAXSURGE:.spec.rollout.strategy.rollingUpdate.maxSurge
kubectl -n p19-08-clusters get machinedeployment -o custom-columns=NAME:.metadata.name,VERSION:.spec.template.spec.version,MAXSURGE:.spec.rollout.strategy.rollingUpdate.maxSurge,MAXUNAVAILABLE:.spec.rollout.strategy.rollingUpdate.maxUnavailable
wk get nodes
CMD

echo '## part 4: a MachineHealthCheck replaces a stopped worker'
echo '## step 12: the class made the MachineHealthChecks; shorten the worker timeout to 60 seconds for the lab'
phase mhc
run <<CMD
kubectl -n $NS get machinehealthcheck
kubectl -n $NS patch cluster $WL --type json -p '[{"op":"add","path":"/spec/topology/workers/machineDeployments/0/healthCheck","value":{"checks":{"unhealthyNodeConditions":[{"type":"Ready","status":"Unknown","timeoutSeconds":60},{"type":"Ready","status":"False","timeoutSeconds":60}]}}}]'
CMD
sleep 10
run <<'CMD'
kubectl -n p19-08-clusters get machinehealthcheck -o json | jq -r '.items[] | .metadata.name + " " + (.spec.selector.matchLabels | tostring) + " " + (.spec.checks.unhealthyNodeConditions | map(.type + "=" + .status + " for " + (.timeoutSeconds | tostring) + "s") | join(", "))' | sed -E 's/^p19-08-wl-//'
CMD

echo '## step 13: stop the worker'"'"'s container (the infrastructure failing), then wait for the replacement'
run <<'CMD'
OLD=$(kubectl -n p19-08-clusters get machines -o name | grep -- -md-0- | cut -d/ -f2)
docker stop "$OLD"
timeline machine_snap 900 machine_replaced
CMD
nodes_ready_wait
run <<'CMD'
kubectl -n p19-08-clusters get events --field-selector reason=MachineMarkedUnhealthy -o custom-columns=REASON:.reason,OBJECT:.involvedObject.name,MESSAGE:.message | cut -c1-170
kubectl -n p19-08-clusters get machines
wk get nodes
CMD

echo '## part 5: cluster-autoscaler with the clusterapi provider'
echo '## step 14: its own identity in the workload cluster, then install it in its own namespace'
phase autoscaler
cat >autoscaler.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: cluster-autoscaler, namespace: $NS_AS}
---
# A ClusterRole, not a Role in $NS: the autoscaler lists these kinds across
# the whole cluster (a Role limited to $NS leaves its machinepools informer
# forbidden). The templates and the access review are for scale-from-zero.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-08-cluster-autoscaler}
rules:
  - apiGroups: [cluster.x-k8s.io]
    resources: [machinedeployments, machinedeployments/scale, machines, machinesets, machinepools]
    verbs: [get, list, watch, update, patch]
  - apiGroups: [infrastructure.cluster.x-k8s.io]
    resources: [devmachinetemplates]
    verbs: [get, list, watch]
  - apiGroups: [authorization.k8s.io]
    resources: [selfsubjectaccessreviews]
    verbs: [create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-08-cluster-autoscaler}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p19-08-cluster-autoscaler}
subjects: [{kind: ServiceAccount, name: cluster-autoscaler, namespace: $NS_AS}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress-allow-api-egress, namespace: $NS_AS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  egress:
    - ports: [{protocol: TCP, port: 443}, {protocol: TCP, port: 6443}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: cluster-autoscaler, namespace: $NS_AS, labels: {app: cluster-autoscaler}}
spec:
  replicas: 1
  selector: {matchLabels: {app: cluster-autoscaler}}
  template:
    metadata: {labels: {app: cluster-autoscaler}}
    spec:
      serviceAccountName: cluster-autoscaler
      automountServiceAccountToken: true # dedicated ServiceAccount; it calls the management API
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: cluster-autoscaler
          image: $CA_IMAGE # registry.k8s.io/autoscaling/cluster-autoscaler:v1.37.0
          command: [/cluster-autoscaler]
          args:
            - --cloud-provider=clusterapi
            - --kubeconfig=/etc/workload/kubeconfig
            - --clusterapi-cloud-config-authoritative
            - --node-group-auto-discovery=clusterapi:namespace=$NS,clusterName=$WL
            - --leader-elect=false
            - --write-status-configmap=false
            - --scan-interval=10s
            - --scale-down-delay-after-add=1m
            - --scale-down-unneeded-time=1m
            - --v=2
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 384Mi}}
          volumeMounts:
            - {name: workload-kubeconfig, mountPath: /etc/workload, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: workload-kubeconfig, secret: {secretName: workload-kubeconfig}}
        - {name: tmp, emptyDir: {}}
YAML
# The autoscaler's own identity in the workload cluster: a ServiceAccount, the
# reads and writes the autoscaler needs there (the cluster-autoscaler-workload
# ClusterRole of upstream's clusterapi example, examples/deployment.yaml at tag
# cluster-autoscaler-1.37.0, without its configmaps and leases rules, which the
# flags --leader-elect=false and --write-status-configmap=false switch off),
# and a token. Never the admin kubeconfig.
cat >autoscaler-workload.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: cluster-autoscaler-lab, namespace: kube-system}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p19-08-cluster-autoscaler-workload}
rules:
  - apiGroups: [""]
    resources: [namespaces, persistentvolumeclaims, persistentvolumes, pods, replicationcontrollers, services]
    verbs: [get, list, watch]
  - apiGroups: [""]
    resources: [nodes]
    verbs: [get, list, update, watch]
  - apiGroups: [""]
    resources: [pods/eviction]
    verbs: [create]
  - apiGroups: [policy]
    resources: [poddisruptionbudgets]
    verbs: [list, watch]
  - apiGroups: [storage.k8s.io]
    resources: [csinodes, storageclasses, csidrivers, csistoragecapacities, volumeattachments]
    verbs: [get, list, watch]
  - apiGroups: [batch]
    resources: [jobs]
    verbs: [list, watch]
  - apiGroups: [apps]
    resources: [daemonsets, replicasets, statefulsets]
    verbs: [list, watch]
  - apiGroups: [""]
    resources: [events]
    verbs: [create, patch]
  - apiGroups: [resource.k8s.io]
    resources: [resourceslices, deviceclasses, resourceclaims]
    verbs: [watch, list, get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p19-08-cluster-autoscaler-workload}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p19-08-cluster-autoscaler-workload}
subjects: [{kind: ServiceAccount, name: cluster-autoscaler-lab, namespace: kube-system}]
YAML
# The Secret's own kubeconfig gives the server address and the CA, never the
# kind get kubeconfig one: the Pod reaches the load balancer by its Docker
# address. Its admin credential is not copied.
run <<'CMD'
(umask 077; clusterctl get kubeconfig p19-08-wl -n p19-08-clusters > wl-secret.kubeconfig)
wk apply -f autoscaler-workload.yaml
(umask 077; wk -n kube-system create token cluster-autoscaler-lab --duration=2h >as.token)
SERVER=$(kubectl --kubeconfig wl-secret.kubeconfig config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl --kubeconfig wl-secret.kubeconfig config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >ca.crt
(umask 077; kubectl --kubeconfig as.kubeconfig config set-cluster workload --server "$SERVER" --certificate-authority ca.crt --embed-certs)
kubectl --kubeconfig as.kubeconfig config set-credentials autoscaler --token "$(cat as.token)"
kubectl --kubeconfig as.kubeconfig config set-context workload --cluster workload --user autoscaler
kubectl --kubeconfig as.kubeconfig config use-context workload
kubectl --kubeconfig as.kubeconfig auth whoami -o jsonpath='{.status.userInfo.username}{"\n"}'
kubectl --kubeconfig as.kubeconfig auth can-i list nodes
kubectl --kubeconfig as.kubeconfig auth can-i get secrets --all-namespaces
kubectl --kubeconfig as.kubeconfig auth can-i create clusterrolebindings
CMD
run <<'CMD'
kubectl create namespace p19-08-autoscaler
kubectl label namespace p19-08-autoscaler pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n p19-08-autoscaler create secret generic workload-kubeconfig --from-file=kubeconfig=as.kubeconfig
kubectl apply -f autoscaler.yaml
CMD

echo '## step 15: give the worker count to the autoscaler: drop replicas from the topology and set the min and max annotations'
run <<'CMD'
kubectl -n p19-08-clusters patch cluster p19-08-wl --type json -p '[{"op":"remove","path":"/spec/topology/workers/machineDeployments/0/replicas"},{"op":"add","path":"/spec/topology/workers/machineDeployments/0/metadata","value":{"annotations":{"cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size":"1","cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size":"2"}}}]'
kubectl -n p19-08-autoscaler rollout status deployment/cluster-autoscaler --timeout=300s
kubectl -n p19-08-clusters get machinedeployment -o json | jq -r '.items[] | "replicas=\(.spec.replicas) min=\(.metadata.annotations["cluster.x-k8s.io/cluster-api-autoscaler-node-group-min-size"]) max=\(.metadata.annotations["cluster.x-k8s.io/cluster-api-autoscaler-node-group-max-size"])"'
CMD
sleep 20
run <<'CMD'
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'node group|clusterapi' | head -4 | cut -c1-200
CMD

echo '## step 16: a Deployment of two Pods that cannot both fit on the worker (each asks for 60 percent of its CPU)'
phase scale-up
ALLOC=$(wk get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[0].status.allocatable.cpu}')
case $ALLOC in *m) ALLOC=${ALLOC%m} ;; *) ALLOC=$((ALLOC * 1000)) ;; esac
REQ=$((ALLOC * 60 / 100))
cat >burst.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_DEMO
  labels: {pod-security.kubernetes.io/enforce: restricted, pod-security.kubernetes.io/audit: restricted, pod-security.kubernetes.io/warn: restricted}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS_DEMO}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: burst, namespace: $NS_DEMO}
spec:
  replicas: 2
  selector: {matchLabels: {app: burst}}
  template:
    metadata: {labels: {app: burst}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: $PAUSE # registry.k8s.io/pause:3.10; it writes nowhere, so no emptyDir
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: ${REQ}m, memory: 16Mi}, limits: {memory: 32Mi}}
YAML
scale_snap() {
  echo "md.replicas=$(kubectl -n "$NS" get machinedeployment -o jsonpath='{.items[0].spec.replicas}') machines=$(kubectl -n "$NS" get machines --no-headers | wc -l | tr -d ' ') nodes=$(wk get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ') pods=$(wk -n "$NS_DEMO" get pods --no-headers 2>/dev/null | awk '{print $3}' | sort | uniq -c | tr -s ' ' | tr '\n' ',')"
}
burst_done() { wk -n "$NS_DEMO" get pods --no-headers | awk '$3 == "Running"' | wc -l | grep -qx 2; }
echo "worker allocatable CPU ${ALLOC}m, each Pod requests ${REQ}m"
run <<'CMD'
wk apply -f burst.yaml
CMD
# The scale-up clock starts here, at the apply: the timeline below counts the
# autoscaler's detection and the Machine's creation too.
TL_T0=$SECONDS
echo '## step 17: the second Pod is Pending, the autoscaler raises the MachineDeployment to 2, a Machine and a Node follow'
# While the new Machine is provisioning, clusterctl move refuses (deliberate).
wait_for "kubectl -n $NS get machines --no-headers | grep -c . | grep -qx 3" 40 3
mkdir refused
run <<'CMD'
clusterctl move --namespace p19-08-clusters --to-directory refused --config clusterctl.yaml
CMD
rm -rf refused
run <<'CMD'
timeline scale_snap 900 burst_done
CMD
run <<'CMD'
wk -n p19-08-demo get pods -o wide --no-headers | awk '{print $1, $3, $7}' | sed -E 's/-[a-z0-9]{5,10}-[a-z0-9]{5}/-<hash>/'
wk -n p19-08-demo get events -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'TriggeredScaleUp|FailedScheduling' | sort -u | cut -c1-200
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'scale-up|scale up' | head -3 | cut -c1-220
CMD

echo '## step 18: delete the Deployment; the node is unneeded, and the autoscaler scales the MachineDeployment back to 1'
phase scale-down
run <<'CMD'
wk -n p19-08-demo delete deployment burst
timeline scale_snap 900 'kubectl -n p19-08-clusters get machinedeployment -o jsonpath="{.items[0].spec.replicas}" | grep -qx 1 && machines_ok 2 v1.37.0'
CMD
run <<'CMD'
kubectl -n p19-08-autoscaler logs deployment/cluster-autoscaler | grep -iE 'scale-down|scale down|removing' | head -3 | cut -c1-220
kubectl -n p19-08-clusters get machines
CMD

echo '## part 6: clusterctl move'
echo '## step 19: move to a directory (the objects, and every Secret the cluster owns, as plain files)'
phase move
run <<'CMD'
clusterctl describe cluster p19-08-wl -n p19-08-clusters | cut -c1-140 | sed 's/ *$//'
(umask 077; mkdir moved; clusterctl move --namespace p19-08-clusters --to-directory moved --config clusterctl.yaml)
ls moved | wc -l
ls moved | cut -d_ -f1 | sort | uniq -c | sort -rn
ls -l moved/Secret_p19-08-clusters_p19-08-wl-ca.yaml | cut -c1-10
grep -c 'tls.key' moved/Secret_p19-08-clusters_p19-08-wl-ca.yaml
kubectl -n p19-08-clusters get cluster p19-08-wl -o jsonpath='spec.paused={.spec.paused}{"\n"}'
CMD
rm -rf moved

echo '## step 20: the footprint at the end, and the peak of each phase'
phase end
sleep 6
run <<'CMD'
footprint
peaks
CMD

echo '## step 21: delete the workload cluster; the Machines and their containers go with it'
run <<'CMD'
kubectl -n p19-08-clusters delete cluster p19-08-wl --wait=true --timeout=300s
docker ps -a --format '{{.Names}}' | grep -c '^p19-08-wl'
docker ps --format '{{.Names}}'
CMD
