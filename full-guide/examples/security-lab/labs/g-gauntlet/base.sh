# Appendix G gauntlet: the kind config per pack, the pack-wide set-up and the
# known-good check. Sourced by g-gauntlet.sh after lib.sh. Frozen with the
# framework: a pack file never edits it.
#
# A pack is registered here, in G_PACKS. For each pack NAME this file defines
#   base_NAME            run once by setup, after both nodes are Ready
#   kind_etcd_args_NAME  (optional) extra etcd extraArgs for the kubeadm patch
#   teardown_NAME        (optional) remove what the pack made outside the cluster
# The core pack's etcd carries a 32 MiB quota, small enough to fill in a minute
# and large enough for the cluster to start (lab 19.05 found 16 MiB too small).
# The other packs keep etcd's default quota. The gpu, data, delivery and
# training add-ons are installed by their scenarios' prep functions, never
# here, so one cluster holds one pack (the training pack never shares a cluster
# with the gpu pack).
# The app pack defines base_app, and known_good_app (more conditions for the
# known-good check), in app-base.sh.

G_PACKS="core gpu data delivery training app"

g_pack_valid() { case " $G_PACKS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# --- the kind config -----------------------------------------------------------

kind_etcd_args_core() {
  printf '              - name: quota-backend-bytes\n                value: "%s"\n' "$G_ETCD_QUOTA"
}

# g_kind_config PACK: print the kind config. One control plane and one worker,
# the node image pinned by digest, the Pod Security admission configuration of
# examples/security-lab/kind/cluster-restricted-default.yaml (the file is
# mounted from a copy under $G_HOME/policies), and etcd with unsafe-no-fsync.
# That flag skips the disk sync. It is here because the lab cluster is
# disposable and a runner's disk is slow. Never set it on a cluster whose data
# you need.
g_kind_config() {
  local pack=$1
  cat <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $G_CLUSTER
nodes:
  - role: control-plane
    image: $G_NODE_IMAGE
    extraMounts:
      - hostPath: $G_HOME/policies/pod-security-admission.yaml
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
              # Lab cluster only: disposable, so the disk sync is skipped.
              - name: unsafe-no-fsync
                value: "true"
$(if type "kind_etcd_args_$pack" >/dev/null 2>&1; then "kind_etcd_args_$pack"; fi)
  - role: worker
    image: $G_NODE_IMAGE
kubeadmConfigPatches:
  - |
    apiVersion: kubelet.config.k8s.io/v1beta1
    kind: KubeletConfiguration
    enableSystemLogQuery: true
YAML
}

# --- pack-wide set-up ------------------------------------------------------------

# The node's resolver file carries the host's search domain, and musl images
# (busybox, curl) stop at the answer the upstream gives for it, so a cluster
# name does not resolve until that line is gone (the logic of
# .github/scripts/lab-runner/dns-check.sh). Probe first; fix only if needed.
g_dns_status() {  # the HTTP status curl gets from the API server by cluster name
  g_probe g-base dnscheck "$G_CURL" curl -sSk -m 10 -o /dev/null -w '%{http_code}\n' https://kubernetes.default.svc.cluster.local/healthz 2>/dev/null | grep -E '^[0-9]{3}$' | head -n 1
}
g_dns_fix() {
  local st n
  st=$(g_dns_status)
  if [ -n "$st" ] && [ "$st" != 000 ]; then echo "g-gauntlet: cluster names resolve from a musl image as they are" >&2; return 0; fi
  echo "g-gauntlet: dropping the search line from each node's resolver file" >&2
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" sh -c 'grep -v "^search" /etc/resolv.conf > /tmp/resolv.new && cat /tmp/resolv.new > /etc/resolv.conf' >&2
  done
  st=$(g_dns_status)
  [ -n "$st" ] && [ "$st" != 000 ]
}

base_all() {
  local n
  kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null || return 1
  # Images the harness uses, pulled once so an inject does not wait for a pull.
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" crictl pull "$G_BUSYBOX" >/dev/null 2>&1
    docker exec "$n" crictl pull "$G_CURL" >/dev/null 2>&1
  done
  # g-base holds only the resolver probe, which calls the API server, so it has
  # no NetworkPolicy (the probe Pod still carries the section 1 baseline).
  g_ns_make g-base "" no 'gauntlet.example/no-network-policy: "the resolver probe calls the API server"' || return 1
  kubectl -n kube-system rollout status deployment/coredns --timeout=120s >/dev/null || return 1
  g_dns_fix || { echo "g-gauntlet: a cluster name does not resolve from a musl image" >&2; return 1; }
}

base_core() {
  base_all || return 1
  # The four control-plane manifests, the kubelet configs, the CNI and
  # containerd registry directories, as they are with no fault in place.
  local n
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" sh -c 'mkdir -p /root/g-saved/base && sha256sum /var/lib/kubelet/config.yaml > /root/g-saved/base/kubelet-config.sha256 && ls /etc/cni/net.d > /root/g-saved/base/cni.list && { ls /etc/containerd/certs.d 2>/dev/null || true; } > /root/g-saved/base/certs.list' || return 1
  done
  docker exec "$G_NODE_CP" sh -c 'mkdir -p /root/g-saved/base/manifests && cp -a /etc/kubernetes/manifests/. /root/g-saved/base/manifests/' || return 1
}
base_gpu() { base_all; }
base_data() { base_all; }
base_delivery() { base_all; }
base_training() { base_all; }

# --- teardown hooks ------------------------------------------------------------------
# A pack that makes something outside the cluster (the data pack's object-store
# container, the delivery pack's Terraform work directory) defines
# teardown_PACK here when its pack lands, or a scenario defines sNN_teardown.
teardown_core() { :; }

# --- the known-good check -------------------------------------------------------------
# What the cluster looks like when nothing is wrong (08.03 section 8: every
# workload Running and Ready, rollouts complete, nothing left from the change).
# Each condition is polled for a bounded time, because a reset returns while the
# cluster is still settling.

g_kg_nodes() {
  [ "$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c '^True$')" = 2 ] || return 1
  [ -z "$(kubectl get nodes -o jsonpath='{.items[*].spec.unschedulable}')" ] || return 1
  ! kubectl get nodes -o jsonpath='{range .items[*]}{range .spec.taints[*]}{.key}={.effect}{"\n"}{end}{end}' | grep -v '^node-role.kubernetes.io/control-plane=NoSchedule$' | grep -q .
}
g_kg_kubelets() {
  [ "$(docker exec "$G_NODE_CP" systemctl is-active kubelet)" = active ] && [ "$(docker exec "$G_NODE_WK" systemctl is-active kubelet)" = active ]
}
g_kg_readyz() { [ "$(kubectl get --raw /readyz 2>/dev/null)" = ok ]; }
g_kg_kubesystem() { kubectl -n kube-system wait --for=condition=Ready pod --all --timeout=5s; }
g_kg_workloads() {
  # One line per workload: kind|name|desired|ready|updated|total. Complete means all equal.
  local out
  out=$(kubectl get deployments,statefulsets,daemonsets -A -o jsonpath='{range .items[*]}{.kind}{"|"}{.metadata.namespace}/{.metadata.name}{"|"}{.spec.replicas}{.status.desiredNumberScheduled}{"|"}{.status.readyReplicas}{.status.numberReady}{"|"}{.status.updatedReplicas}{.status.updatedNumberScheduled}{"|"}{.status.replicas}{.status.currentNumberScheduled}{"\n"}{end}') || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | awk -F'|' '{d=$3+0; if ($4+0!=d || $5+0!=d || $6+0!=d) bad=1} END {exit bad}'
}
g_kg_pods() { [ -z "$(kubectl get pods -A --no-headers --field-selector=status.phase!=Running,status.phase!=Succeeded 2>/dev/null)" ]; }
g_kg_leftovers() {
  # Anything carrying the scenario label without the prep label is left over.
  local sel='gauntlet.example/scenario,!gauntlet.example/prep' a b
  a=$(kubectl get namespaces,clusterroles,clusterrolebindings,persistentvolumes,storageclasses,priorityclasses,customresourcedefinitions,apiservices,validatingwebhookconfigurations,mutatingwebhookconfigurations,validatingadmissionpolicies,validatingadmissionpolicybindings,runtimeclasses -l "$sel" -o name 2>/dev/null)
  b=$(kubectl get pods,services,deployments,statefulsets,daemonsets,jobs,cronjobs,configmaps,secrets,persistentvolumeclaims,poddisruptionbudgets,networkpolicies,horizontalpodautoscalers,serviceaccounts,roles,rolebindings,ingresses -A -l "$sel" -o name 2>/dev/null)
  [ -z "$a$b" ]
}
g_kg_csr() { [ -z "$(kubectl get csr -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[*].type}{"\n"}{end}' 2>/dev/null | awk 'NF<2')" ]; }
g_kg_manifests() {
  docker exec "$G_NODE_CP" sh -c 'cd /etc/kubernetes/manifests && [ "$(ls | wc -l)" = "$(ls /root/g-saved/base/manifests | wc -l)" ] && for f in *; do cmp -s "$f" "/root/g-saved/base/manifests/$f" || exit 1; done'
}
g_kg_node_files() {
  local n
  for n in "$G_NODE_CP" "$G_NODE_WK"; do
    docker exec "$n" sh -c '[ "$(ls /etc/cni/net.d)" = "$(cat /root/g-saved/base/cni.list)" ] && [ "$({ ls /etc/containerd/certs.d 2>/dev/null || true; })" = "$(cat /root/g-saved/base/certs.list)" ] && sha256sum -c /root/g-saved/base/kubelet-config.sha256 >/dev/null' || return 1
  done
}
g_kg_etcd() {
  [ -z "$(g_etcdctl alarm list 2>/dev/null)" ] || return 1
  local size
  size=$(g_etcdctl endpoint status -w json 2>/dev/null | grep -o '"dbSize":[0-9]*' | head -n 1 | cut -d: -f2)
  [ -n "$size" ] && [ "$size" -lt $((G_ETCD_QUOTA / 2)) ]
}

# g_kg DESC SECONDS CMD...: poll CMD; on failure print one line and count it.
g_kg() {
  local d=$1 s=$2; shift 2
  g_wait "$s" "$@" || { echo "known-good: FAILED: $d"; G_KG_BAD=$((G_KG_BAD+1)); }
}

# g_etcd_tidy: compact the history and defragment, then print the database size
# (core only; scenario 3 fills the database on purpose).
g_etcd_tidy() {
  local rev size
  rev=$(g_etcdctl endpoint status -w json 2>/dev/null | grep -o '"revision":[0-9]*' | head -n 1 | cut -d: -f2)
  [ -n "$rev" ] && g_etcdctl compact "$rev" >/dev/null 2>&1
  g_etcdctl defrag >/dev/null 2>&1
  size=$(g_etcdctl endpoint status -w json 2>/dev/null | grep -o '"dbSize":[0-9]*' | head -n 1 | cut -d: -f2)
  echo "etcd: database size ${size:-unknown} bytes after compaction and defragmentation (quota $G_ETCD_QUOTA)"
}

# g_known_good: print "known-good: ok" and return 0, or print one
# "known-good: FAILED: ..." line per failed condition and return 1.
g_known_good() {
  G_KG_BAD=0
  g_kg 'both nodes are Ready and schedulable, with no taint but the control plane'"'"'s' 180 g_kg_nodes
  g_kg 'the kubelet is active on both nodes' 120 g_kg_kubelets
  g_kg 'the API server answers /readyz with ok' 180 g_kg_readyz
  g_kg 'every Pod in kube-system is Ready' 180 g_kg_kubesystem
  g_kg 'every Deployment, StatefulSet and DaemonSet is fully available' 240 g_kg_workloads
  g_kg 'no Pod is Failed or Pending in any namespace' 120 g_kg_pods
  g_kg 'nothing a scenario made is left behind' 120 g_kg_leftovers
  g_kg 'no CertificateSigningRequest is pending' 30 g_kg_csr
  if [ "$(g_state_get pack)" = core ]; then
    g_kg 'the control-plane manifests match the saved copies' 120 g_kg_manifests
    g_kg 'the CNI directory, the registry directory and the kubelet configs are as at set-up' 60 g_kg_node_files
    g_kg 'etcd has no alarm and its database is under half the quota' 60 g_kg_etcd
  fi
  local pack_kg
  pack_kg=known_good_$(g_state_get pack)
  if type "$pack_kg" >/dev/null 2>&1; then "$pack_kg"; fi
  if [ "$G_KG_BAD" -eq 0 ]; then echo "known-good: ok"; return 0; fi
  return 1
}
