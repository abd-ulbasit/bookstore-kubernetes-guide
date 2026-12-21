#!/usr/bin/env bash
# Chapter 12.21: training that survives failure: restarts, checkpoints and training goodput.
# Tier A (kind), with no GPU anywhere: two CPU ranks run torchrun over gloo in the torch
# 2.15.0+cpu image of chapter 12.12, so nothing here measures a GPU, NCCL or real storage.
#
# Part A needs no cluster: the stdlib checkpoint calculators of examples/checkpoint-calc and
# their tests (checkpoint size, write time, the Young and Daly interval, restart cost, training
# goodput, a spare pool), and the Llama 3 interruption figures worked through.
#
# Part B creates a kind cluster of its own, p12-21-train (one control-plane node and one
# worker, so both ranks and the one local-path volume sit on the worker), and installs JobSet
# v0.13.1, Kubeflow Trainer v2.4.0 and Kueue v0.21.1, each in a restricted namespace and its
# image pinned by digest. It builds the training image p12-21/train:dev (12.12's hash-pinned
# recipe plus numpy), runs a TrainJob to completion, and then, on JobSets, each failure drill:
# a group restart until maxRestarts, an eviction that does not spend the restart budget, a
# torchrun elastic run with a RestartJob rule, a restore at another world size, a hung rank, a
# SIGTERM flush inside and outside the grace period, and a Kueue preemption with a resume. Four
# failures are labelled "deliberate" (steps 9, 12, 14 and 15); the hang of step 16 and the 2 s grace
# period of step 17 fail on purpose without the label. It ends with the memory footprint.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and the disk may
# be slow. Never set it on a cluster whose data you need. The script refuses to run if a kind
# cluster of that name exists, checks that the kubectl context starts with kind-, and deletes
# its own cluster, image and work directory on exit. Namespaces: p12-21-train (the ranks, the
# queue objects and the volume), p12-21-jobset, p12-21-trainer and p12-21-kueue, all restricted
# with no exception. A kind node is a container on the machine that runs kind, and the lab
# builds one image with Docker and loads it into the worker. Nothing reaches a cloud.
#
# Tools. kind, kubectl and helm are downloaded at a pinned release and checked against a
# SHA-256; the three charts are checked against a pinned SHA-256 before helm sees them. Run it
# with the harness as cluster=none. About 15 minutes on a 4 vCPU runner (the torch image build is
# the longest wait); a laptop with a loaded Docker VM needs longer.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }
# wait_until SECONDS CMD...: poll every 2 seconds until CMD succeeds (CMD may be eval '...').
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 2; done; }

KIND_V=v0.33.0 KUBECTL_V=v1.37.2 HELM_V=v3.22.1 JOBSET_V=0.13.1 TRAINER_V=2.4.0 KUEUE_V=0.21.1
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
JOBSET_TAG='v0.13.1@sha256:f4cb85f3261bb141b94535e42a070f370459c6cd8ec07924705708bf7ca552aa' # index digest of v0.13.1
TRAINER_TAG='v2.4.0@sha256:2bb1f9675207119ae59850db40325b7078a5edeb19db1d90d1cb8eba20522bc7' # index digest of v2.4.0
KUEUE_TAG='v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb' # index digest of v0.21.1
PYBASE=python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016 # 3.12-slim
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
JOBSET_CHART_SHA=976eeb2963e32f99597078cb5ff3385cbc9aea8650a0f6e8044924460de8c207
TRAINER_CHART_SHA=b3aabe73ed562499ee35a71675257423ce3d7767c6d2f8e0a3d677dcea79110a
KUEUE_CHART_SHA=10041fa9d285d08f36a4da1568a420919567d24a36907424d36ab8c97368108b
CLUSTER=p12-21-train W=p12-21-train-worker NS=p12-21-train JSNS=p12-21-jobset TRNS=p12-21-trainer KQNS=p12-21-kueue
IMG=p12-21/train:dev

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
LABS="$REPO/full-guide/examples/security-lab/labs"
CALC="$REPO/full-guide/examples/checkpoint-calc"
TRAIN="$REPO/full-guide/examples/bookstore/ml/dcp-train"
[ -f "$PSA" ] && [ -f "$CALC/checkpoint_calc.py" ] && [ -f "$TRAIN/train.py" ] && [ -f "$LABS/12-12-requirements.txt" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in python3 jq curl docker; do command -v "$t" >/dev/null 2>&1 || { echo "$t is needed" >&2; exit 2; }; done
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin img
export KUBECONFIG="$work/kubeconfig"
export PATH="$work/bin:$PATH"
CREATED=
cleanup() {
  [ -n "$CREATED" ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  docker image rm "$IMG" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The pinned SHA-256 of each download, copied from the file each project publishes beside its release.
case "$os-$arch" in
  linux-amd64)  KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
# get NAME URL PINNED_SHA256 PUBLISHED DEST: download, then compare the file with the pin and the pin with the
# checksum the project publishes. PUBLISHED is a checksum file's URL, or - when the project publishes none
# for this file; then the pin is the only check. A mismatch removes the file.
get() {
  curl -fsSL --retry 3 -o "$5" "$2" || { echo "$1: download failed"; return 1; }
  local got pub=$3 how="matches the pin only"
  got=$(sha256_of "$5")
  case "$4" in -) ;; *) pub=$(curl -fsSL --retry 3 "$4" | cut -d' ' -f1); how="matches the pin and the published file" ;; esac
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] && echo "$1: sha256 ${3:0:16}... $how" || { echo "$1: CHECKSUM MISMATCH"; rm -f "$5"; return 1; }
}

# ---- functions ----
# The JSON array form of a space-separated word list, for a container command.
jarr() { local o= w; for w in $1; do o="$o${o:+,}\"$w\""; done; printf '[%s]' "$o"; }
# Newest live Pod of a child Job, its last logged step (rank 0 logs), and the JobSet's own counters.
pod_of() { kubectl -n $NS get pods -l "jobset.sigs.k8s.io/jobset-name=$1,jobset.sigs.k8s.io/job-index=$2" -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'; }
step_of() { kubectl -n $NS logs "$1" 2>/dev/null | grep -o ' step=[0-9][0-9]*' | tail -1 | cut -d= -f2; }
wait_step() { wait_until 300 eval '[ "$(step_of "$(pod_of '$1' 0)")" -ge '$2' ] 2>/dev/null'; }
# wait_more JOBSET N: until rank 0 has logged N more steps than it has now.
wait_more() { local c; wait_until 120 eval '[ -n "$(step_of "$(pod_of '$1' 0)")" ]'; c=$(step_of "$(pod_of $1 0)"); wait_step $1 $(( ${c:-0} + $2 )); }
uids() { kubectl -n $NS get pods -l "jobset.sigs.k8s.io/jobset-name=$1" -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null) | .metadata.uid[0:8]] | join(" ")'; }
tj0() { kubectl -n $NS get pods -l "jobset.sigs.k8s.io/jobset-name=$1,batch.kubernetes.io/job-completion-index=0" -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty'; }
js_status() { kubectl -n $NS get jobset "$1" -o json | jq -c '{restarts: .status.restarts, restartsCountTowardsMax: .status.restartsCountTowardsMax, jobRestarts: [.status.replicatedJobsStatus[]? | {rj: .name, restarts: .jobRestarts, countTowardsMax: .jobRestartsCountTowardsMax}], conditions: [.status.conditions[]? | select(.status == "True") | .type + "/" + .reason]}'; }
now() { local t; t=$(date +%s.%N); case "$t" in *N) date +%s ;; *) echo "$t" ;; esac; }
# kill_rank JOBSET INDEX [GRACE]: delete that rank's Pod; GRACE 0 force-deletes it, as a lost node would (no clean exit).
kill_rank() {
  local p; p=$(pod_of $1 $2)
  if [ "$3" = 0 ]; then kubectl -n $NS delete pod "$p" --wait=false --grace-period=0 --force >/dev/null 2>&1
  else kubectl -n $NS delete pod "$p" --wait=false ${3:+--grace-period=$3} >/dev/null 2>&1; fi
}
evict_rank() { local p; p=$(pod_of $1 $2); kubectl create --raw "/api/v1/namespaces/$NS/pods/$p/eviction" -f - >/dev/null <<JSON
{"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": "$p", "namespace": "$NS"}}
JSON
echo "$p"; }
# snap_until_new JOBSET OLD_RANK0 FILE: keep a copy of the old rank 0's log until the Pod is replaced.
snap_until_new() { wait_until 180 eval 'kubectl -n $NS logs '$2' >'$3'.new 2>/dev/null && mv '$3'.new '$3'; p=$(pod_of '$1' 0); [ -n "$p" ] && [ "$p" != '$2' ]'; }
# resume_report JOBSET KILL_EPOCH OLD_RANK0_POD: the old rank 0's last step, what the new rank 0 resumed from, and what it cost.
resume_report() {
  local p t1 r last from
  snap_until_new $1 $3 old0.log
  last=$(grep -o ' step=[0-9][0-9]*' old0.log | tail -1 | cut -d= -f2)
  wait_until 240 eval 'p=$(pod_of '$1' 0); kubectl -n $NS logs "$p" 2>/dev/null | grep -q " step="'
  p=$(pod_of $1 0); r=$(kubectl -n $NS logs "$p" | grep -m1 -E 'resumed|start step=0')
  t1=$(kubectl -n $NS logs "$p" | grep -m1 ' step=' | sed 's/^t=\([0-9.]*\).*/\1/')
  from=$(echo "$r" | sed -E 's/.*(resumed step|start step)=([0-9]+).*/\2/')
  echo "$r" | sed 's/^t=[0-9.]* //'
  echo "the old rank 0 logged step $last last; the new one resumed at step $from: $((last - from)) steps lost; $(awk -v a="$t1" -v b="$2" 'BEGIN{printf "%.0f", a-b}') s from the kill to the first new step"
}
ns_yaml() { cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
YAML
}
# The pod spec every rank uses (the section 1 baseline), at the indent of a JobSet child Job. $1 is the container
# name, $2 the grace period, $3 the image (default: the training image), $4 an optional command as a JSON array.
pod_spec() { cat <<YAML
              restartPolicy: Never
              automountServiceAccountToken: false
              terminationGracePeriodSeconds: $2
              securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
              containers:
                - name: $1
                  image: ${3:-$IMG}
${4:+                  command: $4
}                  env:
                    - {name: HOME, value: /tmp}
                    - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
                    - {name: OMP_NUM_THREADS, value: "1"}
$ENVX
                    - {name: NODE_RANK, valueFrom: {fieldRef: {fieldPath: "metadata.annotations['jobset.sigs.k8s.io/job-index']"}}}
                  securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
                  resources: {requests: {cpu: 500m, memory: 512Mi}, limits: {memory: 1Gi}}
                  volumeMounts: [{name: tmp, mountPath: /tmp}, {name: ckpt, mountPath: /ckpt}]
              volumes:
                - {name: tmp, emptyDir: {}}
                - {name: ckpt, persistentVolumeClaim: {claimName: p12-21-ckpt}}
YAML
}
# jobset NAME SHAPE: SHAPE is group (no rules), evict (podFailurePolicy and a rule) or elastic (torchrun c10d and a RestartJob rule).
# Knobs, as variables: REPL (child Jobs, default 2), MAXR (maxRestarts), GRACE, DEADLINE (a child Job's activeDeadlineSeconds), TARGS (train.py arguments).
jobset() {
  local n=$1 shape=$2 rules= pfp= launch dl= repl=${REPL:-2} ENVX=
  case $shape in
    evict) rules='    rules:
      - {name: evicted, action: RestartJobSetAndIgnoreMaxRestarts, onJobFailureReasons: [PodFailurePolicy]}'
           pfp='          podFailurePolicy:
            rules:
              - {action: FailJob, onPodConditions: [{type: DisruptionTarget, status: "True"}]}' ;;
    elastic) rules='    rules:
      - {name: oneRank, action: RestartJob, targetReplicatedJobs: [rank]}' ;;
  esac
  if [ "$shape" = elastic ]; then
    # Three settings together made the scale-up work (see "What did not work the first time"): the shared agent store off, a dead node dropped
    # after 2 s x 3 instead of 5 s x 3, and --fail-backoff in the training arguments, longer than that window.
    ENVX='                    - {name: TORCH_DISABLE_SHARE_RDZV_TCP_STORE, value: "1"}'
    launch="torchrun --nnodes=1:2 --nproc-per-node=1 --rdzv-backend=c10d --rdzv-endpoint=$n-rank-0-0.$n:29400 --rdzv-id=$n --rdzv-conf=last_call_timeout=5,keep_alive_interval=2,keep_alive_max_attempt=3 --max-restarts=3"
  else launch="torchrun --nnodes=$repl --nproc-per-node=1 --node-rank=\$(NODE_RANK) --master-addr=$n-rank-0-0.$n --master-port=29500"; fi
  [ -n "$DEADLINE" ] && dl="          activeDeadlineSeconds: $DEADLINE"
  cat <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata: {name: $n, namespace: $NS, labels: {app.kubernetes.io/part-of: p12-21}}
spec:
  failurePolicy:
    maxRestarts: ${MAXR:-3}
$rules
  replicatedJobs:
    - name: rank
      replicas: $repl
      template:
        spec:
          parallelism: 1
          completions: 1
          backoffLimit: 0
$dl
$pfp
          template:
            metadata: {labels: {ml.bookstore/training-group: p12-21}}
            spec:
$(pod_spec trainer "${GRACE:-30}" "" "$(jarr "$launch /app/train.py $TARGS")")
YAML
}
# drill_end JOBSET: delete it and wait until its Pods are gone.
drill_end() { kubectl -n $NS delete jobset "$1" --wait=false >/dev/null 2>&1; wait_until 120 eval '[ -z "$(kubectl -n $NS get pods -l jobset.sigs.k8s.io/jobset-name='$1' -o name)" ]'; }
# ---- end of functions ----

echo '## step 1: the tools, each at a pinned release and checked against a SHA-256'
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" bin/kind || exit 2
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" bin/kubectl || exit 2
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" helm.tgz || exit 2
tar -xzf helm.tgz -C . "$os-$arch/helm" && mv "$os-$arch/helm" bin/helm
chmod +x bin/kind bin/kubectl bin/helm
get "JobSet chart $JOBSET_V" "https://github.com/kubernetes-sigs/jobset/releases/download/v$JOBSET_V/jobset-$JOBSET_V.tgz" "$JOBSET_CHART_SHA" - "jobset-$JOBSET_V.tgz" || exit 2
get "Kueue chart $KUEUE_V" "https://github.com/kubernetes-sigs/kueue/releases/download/v$KUEUE_V/kueue-$KUEUE_V.tgz" "$KUEUE_CHART_SHA" - "kueue-$KUEUE_V.tgz" || exit 2
# The Trainer chart is an OCI artifact: helm pulls it, and the file must match the layer digest the registry publishes.
helm pull oci://ghcr.io/kubeflow/charts/kubeflow-trainer --version "$TRAINER_V" >/dev/null 2>&1
if [ "$(sha256_of kubeflow-trainer-$TRAINER_V.tgz 2>/dev/null)" = "$TRAINER_CHART_SHA" ]; then echo "Trainer chart $TRAINER_V: sha256 ${TRAINER_CHART_SHA:0:16}... matches the pin"
else echo "Trainer chart $TRAINER_V: CHECKSUM MISMATCH"; rm -f "kubeflow-trainer-$TRAINER_V.tgz"; exit 2; fi
run <<'CMD'
kind version; kubectl version --client | head -1; helm version --short
CMD

echo '## part A: the checkpoint arithmetic, no cluster'
mkdir -p calc && cp "$CALC"/*.py calc/
echo '## step 2: the calculators and their tests (the ZeRO paper and Llama 3 figures are tests)'
run <<'CMD'
python3 --version
python3 -I -m unittest discover -s calc 2>&1 | tail -4
CMD
check "the calculator tests pass" python3 -I -m unittest discover -s calc
echo '## step 3: size, then write time, for a 70 billion parameter model on one gp3 volume at its published maximum'
run <<'CMD'
python3 -I calc/checkpoint_calc.py size --params 70e9
python3 -I calc/checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 1
python3 -I calc/checkpoint_calc.py write --size-gb 980 --mibs 2000 --writers 64
CMD
echo '## step 4: the Young and Daly interval, and what it does to training goodput (an example fleet, not a measurement)'
run <<'CMD'
python3 -I calc/checkpoint_calc.py interval --write-s 60 --mtbf-h 10 --restart-s 300
python3 -I calc/checkpoint_calc.py goodput --write-s 60 --mtbf-h 10 --restart-s 300
python3 -I calc/checkpoint_calc.py goodput --write-s 60 --mtbf-h 10 --restart-s 300 --interval-s 7200
CMD
echo '## step 5: the Llama 3 figures, and a spare pool for 64 nodes'
run <<'CMD'
python3 -I calc/checkpoint_calc.py llama3
python3 -I calc/checkpoint_calc.py spares --nodes 64 --rate-per-node-day 0.00296 --repair-h 48 --risk 0.01
python3 -I calc/checkpoint_calc.py spares --nodes 64 --rate-per-node-day 0.00296 --repair-h 168 --risk 0.01
CMD

echo '## part B: a cluster of its own'
echo '## step 6: kind create, one control-plane node and one worker, Pod Security restricted by default, etcd with fsync off (lab only)'
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "refusing to run: a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2; fi
cp "$PSA" pod-security-admission.yaml
cat >kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - {hostPath: $work/pod-security-admission.yaml, containerPath: /etc/kubernetes/policies/pod-security-admission.yaml, readOnly: true}
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
  - role: worker
    image: $NODE_IMAGE
YAML
CREATED=1
t0=$SECONDS
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind-create.log 2>&1 || { tail -8 kind-create.log; exit 1; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) echo "kubectl context: $ctx"; echo "the cluster was ready after $((SECONDS-t0)) seconds"; echo ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
kubectl wait --for=condition=Ready nodes --all --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl get nodes
CMD

echo '## step 7: four namespaces, all restricted; the ranks'"'"' NetworkPolicy; the checkpoint volume'
for n in $NS $JSNS $TRNS $KQNS; do ns_yaml $n; done | kubectl apply -f - >/dev/null
cat >netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-training-group, namespace: $NS}
spec:
  podSelector: {matchLabels: {ml.bookstore/training-group: p12-21}}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{podSelector: {matchLabels: {ml.bookstore/training-group: p12-21}}}]
  egress:
    - to: [{podSelector: {matchLabels: {ml.bookstore/training-group: p12-21}}}]
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: p12-21-ckpt, namespace: $NS}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 2Gi}}}
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
kubectl get ns "$NS" "$JSNS" "$TRNS" "$KQNS" -L pod-security.kubernetes.io/enforce
kubectl get storageclass
CMD

echo '## step 8: the training image, built here from 12.12'"'"'s digest-pinned base and hash-pinned wheels, plus numpy'
cat "$LABS/12-12-requirements.txt" "$LABS/12-21-requirements.txt" >img/requirements.txt
cp "$TRAIN/train.py" img/train.py
cat >img/Dockerfile <<DOCKER
FROM $PYBASE
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes --no-deps --index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple -r /tmp/requirements.txt \\
 && python -c "import torch, numpy, torch.distributed as d; print('torch', torch.__version__, 'numpy', numpy.__version__, 'gloo', d.is_gloo_available())"
COPY train.py /app/train.py
USER 65532:65532
DOCKER
t0=$SECONDS
run <<'CMD'
docker build --progress=plain -t "$IMG" img 2>&1 | grep -E 'torch 2\.|ERROR' | sed 's/^#[0-9]* [0-9.]* //'
docker image inspect "$IMG" --format '{{.Size}} bytes'
kind load docker-image "$IMG" --name "$CLUSTER" --nodes "$W" >/dev/null 2>&1; echo "kind load exit=$?"
CMD
echo "the image was built and loaded in $((SECONDS-t0)) seconds"; echo

echo '## step 9: install JobSet '"$JOBSET_V"', refuse a RestartJob rule while its feature gate is off (deliberate), then turn the gate on'
cat >jobset-values.yaml <<YAML
image: {tag: "$JOBSET_TAG"}
YAML
run <<'CMD'
helm install jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait -f jobset-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$JSNS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
CMD
cat >probe-restartjob.yaml <<YAML
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata: {name: probe, namespace: $NS}
spec:
  failurePolicy:
    maxRestarts: 1
    rules: [{name: oneRank, action: RestartJob}]
  replicatedJobs:
    - name: rank
      template:
        spec:
          template:
            spec:
              restartPolicy: Never
              containers: [{name: c, image: $BUSYBOX}]
YAML
wait_until 120 eval 'kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | grep -qv "failed calling webhook"'
run <<'CMD'
kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | cut -c1-230
CMD
cat >jobset-values.yaml <<YAML
image: {tag: "$JOBSET_TAG"}
controller: {featureGates: {RestartJob: true}}
YAML
run <<'CMD'
helm upgrade jobset "jobset-$JOBSET_V.tgz" -n "$JSNS" --wait -f jobset-values.yaml 2>&1 | grep -E '^(STATUS|REVISION)'
kubectl -n "$JSNS" rollout restart deploy 2>&1; kubectl -n "$JSNS" rollout status deploy --timeout=120s
kubectl -n "$JSNS" get configmap -o jsonpath='{.items[0].data.controller_manager_config\.yaml}' | grep -A2 featureGates
CMD
wait_until 90 eval 'kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | grep -q "dry run"'
run <<'CMD'
kubectl apply --dry-run=server -f probe-restartjob.yaml 2>&1 | cut -c1-200
CMD

echo '## step 10: install Kubeflow Trainer '"$TRAINER_V"' on the JobSet above (the chart'"'"'s own JobSet is off), then a TrainJob that overrides the runtime'"'"'s image'
cat >trainer-values.yaml <<YAML
jobset: {install: false}
image: {tag: "$TRAINER_TAG"}
YAML
run <<'CMD'
helm install kubeflow-trainer "kubeflow-trainer-$TRAINER_V.tgz" -n "$TRNS" --wait --timeout 5m -f trainer-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$TRNS" get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image
kubectl get crd -o name | grep -E 'trainer.kubeflow.org|jobset'
CMD
cat >runtime.yaml <<YAML
apiVersion: trainer.kubeflow.org/v1alpha1
kind: TrainingRuntime
metadata: {name: torch-cpu, namespace: $NS, labels: {trainer.kubeflow.org/framework: torch}}
spec:
  mlPolicy: {numNodes: 2, torch: {}}
  template:
    spec:
      failurePolicy: {maxRestarts: 2}
      replicatedJobs:
        - name: node
          template:
            metadata: {labels: {trainer.kubeflow.org/trainjob-ancestor-step: trainer}}
            spec:
              backoffLimit: 0
              template:
                metadata: {labels: {ml.bookstore/training-group: p12-21}}
                spec:
$(pod_spec node 10 "$PYBASE" | sed 's/^/    /;/NODE_RANK/d')
---
apiVersion: trainer.kubeflow.org/v1alpha1
kind: TrainJob
metadata: {name: first, namespace: $NS}
spec:
  runtimeRef: {name: torch-cpu, apiGroup: trainer.kubeflow.org, kind: TrainingRuntime}
  trainer:
    image: $IMG
    numNodes: 2
    numProcPerNode: 1
    command: [torchrun, /app/train.py]
    args: [--run-dir, /ckpt/first, --steps, "40", --ckpt-every, "20", --step-sleep, "0.2", --mode, sync]
YAML
wait_until 120 eval 'kubectl apply --dry-run=server -f runtime.yaml 2>&1 | grep -qv "failed calling webhook"'
run <<'CMD'
kubectl apply -f runtime.yaml
CMD
wait_until 300 eval '[ "$(kubectl -n $NS get trainjob first -o jsonpath="{.status.conditions[?(@.type==\"Complete\")].status}")" = True ]'
run <<'CMD'
kubectl -n "$NS" get trainjob first -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
kubectl -n "$NS" get jobset first -o jsonpath='{.spec.failurePolicy}{"\n"}{.spec.replicatedJobs[0].template.spec.parallelism}{" pods in one Indexed Job, backoffLimit "}{.spec.replicatedJobs[0].template.spec.backoffLimit}{"\n"}'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=first -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,IMAGE:.spec.containers[0].image
kubectl -n "$NS" get pod "$(tj0 first)" -o json | jq -r '.spec.containers[0].env[] | select(.name | startswith("PET_")) | "\(.name)=\(.value // .valueFrom.fieldRef.fieldPath)"'
kubectl -n "$NS" logs "$(tj0 first)" | grep -E 'start|ckpt|done|peak_rss' | sed 's/^t=[0-9.]* //'
CMD
kubectl -n $NS delete trainjob first --wait=false >/dev/null 2>&1

echo '## step 11: the cost of a checkpoint, synchronous then asynchronous (75 MiB of state, the writer throttled to 20 MiB/s: a stand-in for a slow tier)'
for mode in sync async; do
  TARGS="--run-dir /ckpt/$mode --steps 40 --ckpt-every 10 --hidden 2048 --step-sleep 0.1 --throttle-mibs 20 --mode $mode" jobset $mode group | kubectl apply -f - >/dev/null
  wait_until 240 eval '[ "$(kubectl -n $NS get jobset '$mode' -o jsonpath="{.status.terminalState}")" = Completed ]'
  echo "mode=$mode"
  kubectl -n $NS logs "$(pod_of $mode 0)" | grep -E 'ckpt' | sed 's/^t=[0-9.]* world=2 //'
  kubectl -n $NS logs "$(pod_of $mode 0)" | grep ' step=' | sed 's/^t=\([0-9.]*\) .*/\1/' | awk 'NR==1{f=$1} {l=$1} END{printf "%.3f s per step over %d steps, saves included\n", (l-f)/(NR-1), NR}'
  drill_end $mode
done
echo

echo '## step 12: group restart. Two child Jobs of one Pod each, backoffLimit 0, no rules, maxRestarts 2. Delete a rank: the default RestartJobSet recreates both Jobs'
MAXR=2 GRACE=10 TARGS="--run-dir /ckpt/grp --steps 400 --ckpt-every 10 --step-sleep 0.3" jobset grp group | kubectl apply -f - >/dev/null
wait_step grp 25
run <<'CMD'
kubectl -n "$NS" get jobset grp -o jsonpath='{.spec.failurePolicy}{"\n"}'
js_status grp
CMD
: >grp.log
for i in 1 2; do
  old0=$(pod_of grp 0); [ $i = 1 ] || wait_step grp $((20 * i + 5))
  before=$(uids grp)
  echo "--- kill $i: the rank 1 Pod is deleted (a plain delete, not an eviction)"
  tk=$(now); kill_rank grp 1
  resume_report grp "$tk" "$old0"; grep ckpt old0.log >>grp.log
  echo "Pod UIDs before: $before"; echo "Pod UIDs after:  $(uids grp) (both ranks are new: the survivor was recreated too)"
  js_status grp
done
echo "--- kill 3, deliberate: a third failure goes past maxRestarts"
wait_step grp 65
kill_rank grp 1; kubectl -n $NS logs "$(pod_of grp 0)" | grep -E 'ckpt' >>grp.log
wait_until 120 eval '[ "$(kubectl -n $NS get jobset grp -o jsonpath="{.status.terminalState}")" = Failed ]'
run <<'CMD'
js_status grp
kubectl -n "$NS" get events --field-selector involvedObject.kind=JobSet,involvedObject.name=grp -o custom-columns=REASON:.reason,MESSAGE:.message | cut -c1-150
kubectl -n "$NS" get events --field-selector involvedObject.kind=Job -o custom-columns=REASON:.reason,MESSAGE:.message | sort | uniq -c
CMD

echo '## step 13: restore the 2-rank checkpoint of step 12 on ONE rank (the saved world size is 2, the new one is 1)'
REPL=1 TARGS="--run-dir /ckpt/grp --steps 1" jobset restore1 group | kubectl apply -f - >/dev/null
wait_until 180 eval '[ "$(kubectl -n $NS get jobset restore1 -o jsonpath="{.status.terminalState}")" = Completed ]'
run <<'CMD'
kubectl -n "$NS" logs "$(pod_of restore1 0)" | grep -E 'resumed|done' | sed 's/^t=[0-9.]* //'
CMD
rlog=$(kubectl -n $NS logs "$(pod_of restore1 0)"); S=$(echo "$rlog" | grep -o 'from=step-[0-9]*' | cut -d- -f2); W1=$(echo "$rlog" | grep -o 'wsum=[-0-9.]*' | head -1)
W2=$(grep "step-$S" grp.log | grep -o 'wsum=[-0-9.]*' | tail -1)
echo "the 2-rank run logged for step-$S: $W2; the 1-rank restore read: $W1"
check "the weights restored at world size 1 equal the weights saved at world size 2" test -n "$W1" -a "$W1" = "$W2"
drill_end restore1; drill_end grp

echo '## step 14: eviction without spending the budget. podFailurePolicy FailJob on DisruptionTarget, and a JobSet rule on the reason PodFailurePolicy; maxRestarts 1'
MAXR=1 GRACE=10 TARGS="--run-dir /ckpt/evict --steps 600 --ckpt-every 10 --step-sleep 0.3" jobset evict evict | kubectl apply -f - >/dev/null
wait_step evict 25
for i in 1 2; do
  old0=$(pod_of evict 0); tk=$(now)
  echo "--- eviction $i through the Eviction API"
  p=$(evict_rank evict 1)
  kubectl -n $NS get pod "$p" -o json | jq -c '[.status.conditions[] | select(.type == "DisruptionTarget") | .type + "/" + .reason + "/" + .status]'
  resume_report evict "$tk" "$old0" | tail -1
  js_status evict; sleep 8
done
echo "--- a plain delete of the same Pod: no DisruptionTarget, so the default RestartJobSet applies and spends the budget"
old0=$(pod_of evict 0); p=$(pod_of evict 1); kill_rank evict 1
kubectl -n $NS get pod "$p" -o json | jq -c '[.status.conditions[] | select(.type == "DisruptionTarget")] | length | "DisruptionTarget conditions on the deleted Pod: \(.)"'
wait_until 90 eval '[ -n "$(pod_of evict 0)" ] && [ "$(pod_of evict 0)" != '$old0' ]'; sleep 6
run <<'CMD'
js_status evict
CMD
echo "--- a second plain delete, deliberate: maxRestarts 1 is now spent"
kill_rank evict 1
wait_until 120 eval '[ "$(kubectl -n $NS get jobset evict -o jsonpath="{.status.terminalState}")" = Failed ]'
run <<'CMD'
js_status evict
CMD
drill_end evict

echo '## step 15: torchrun elastic. c10d, --nnodes=1:2, one child Job per rank, one rule: RestartJob on the rank Jobs'
GRACE=10 MAXR=6 TARGS="--run-dir /ckpt/el --steps 900 --ckpt-every 10 --step-sleep 0.3 --fail-backoff 8" jobset el elastic | kubectl apply -f - >/dev/null
wait_step el 25
p0=$(pod_of el 0)
echo "--- the worker node is cordoned (no capacity for a replacement), then rank 1 is force-deleted: a lost node, not a clean exit; rank 0's Pod is $p0"
kubectl cordon "$W" >/dev/null; kill_rank el 1 0
wait_until 150 eval 'kubectl -n $NS logs '$p0' | grep -q "world=1 resumed"'
run <<'CMD'
kubectl -n "$NS" logs "$p0" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=el -o custom-columns=NAME:.metadata.name,PHASE:.status.phase
js_status el
CMD
wait_more el 15
echo "--- the node is uncordoned: the recreated rank 1 Pod starts, joins the rendezvous, and rank 0 restarts its worker to admit it"
kubectl uncordon "$W" >/dev/null
wait_until 180 eval 'kubectl -n $NS logs '$p0' | awk "/world=1 resumed/ {f=1} f && /world=2 resumed/ {ok=1} END {exit !ok}"'
run <<'CMD'
kubectl -n "$NS" logs "$p0" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //'
echo "rank 0 is still Pod $p0: $([ "$(pod_of el 0)" = "$p0" ] && echo yes || echo no)"
js_status el
CMD
wait_more el 5
echo "--- kill the store host (rank 0) the same way, deliberate: what happens to the survivor"
r1=$(pod_of el 1); kill_rank el 0 0
for i in $(seq 1 25); do kubectl -n $NS logs "$r1" >old1.log.new 2>/dev/null && mv old1.log.new old1.log; sleep 2; done
echo "the survivor's last words, from rank 1's log:"; grep -iE 'DistStoreError|Error|closed|timed out|wait timeout' old1.log | tail -n 2 | cut -c1-200
run <<'CMD'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=el -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,CREATED:.metadata.creationTimestamp
js_status el
kubectl -n "$NS" logs "$(pod_of el 0)" | grep -E 'resumed|start step' | sed 's/^t=[0-9.]* //' | tail -2
CMD
drill_end el

echo '## step 16: a hung rank. SIGSTOP on one rank'"'"'s worker; the other blocks in all-reduce until the process-group timeout (20 s) raises'
GRACE=5 MAXR=3 TARGS="--run-dir /ckpt/hang --steps 600 --ckpt-every 10 --step-sleep 0.3 --pg-timeout 20" jobset hang group | kubectl apply -f - >/dev/null
wait_step hang 25
old0=$(pod_of hang 0); tk=$(now)
run <<'CMD'
kubectl -n "$NS" exec "$(pod_of hang 1)" -- sh -c 'kill -STOP $(cat /tmp/worker.pid) && echo "rank 1 worker stopped"'
CMD
resume_report hang "$tk" "$old0"
echo "rank 0 said, before its Pod was replaced:"; grep -iE 'timed out|timeout|connection|error' old0.log | head -n 2 | cut -c1-200
js_status hang; drill_end hang
echo '--- the outer bound: the process-group timeout is 600 s, so only the child Job'"'"'s activeDeadlineSeconds (75 s) ends the hang'
DEADLINE=75 GRACE=5 MAXR=1 TARGS="--run-dir /ckpt/hang2 --steps 600 --ckpt-every 10 --step-sleep 0.3 --pg-timeout 600" jobset hang2 group | kubectl apply -f - >/dev/null
wait_step hang2 25; tk=$(now)
kubectl -n $NS exec "$(pod_of hang2 1)" -- sh -c 'kill -STOP $(cat /tmp/worker.pid)'
wait_until 150 eval 'kubectl -n $NS get events --field-selector involvedObject.kind=Job | grep -q DeadlineExceeded'
echo "a child Job failed with DeadlineExceeded $(awk -v a="$(now)" -v b="$tk" 'BEGIN{printf "%.0f", a-b}') s after the stop"
run <<'CMD'
kubectl -n "$NS" get events --field-selector involvedObject.kind=Job -o custom-columns=REASON:.reason,MESSAGE:.message | grep DeadlineExceeded | head -n 2 | cut -c1-140
js_status hang2
CMD
drill_end hang2

echo '## step 17: a SIGTERM flush. Every rank saves at the next step and exits 143; first inside the grace period, then with a grace period (2 s) shorter than the save (75 MiB at 20 MiB/s)'
GRACE=30 MAXR=5 TARGS="--run-dir /ckpt/term --steps 800 --ckpt-every 40 --hidden 2048 --throttle-mibs 20 --step-sleep 0.3 --sigterm-save 1" jobset term group | kubectl apply -f - >/dev/null
wait_step term 45
for g in 30 2; do
  old0=$(pod_of term 0); tk=$(now)
  echo "--- delete a rank with a grace period of $g s, while rank 0 is at step $(step_of "$old0")"
  kill_rank term 1 $g
  resume_report term "$tk" "$old0"
  kubectl -n $NS get pods -l jobset.sigs.k8s.io/jobset-name=term -o custom-columns=NAME:.metadata.name,PHASE:.status.phase; js_status term
  grep -E 'saved-on-sigterm|ckpt step' old0.log | tail -n 2 | sed 's/^t=[0-9.]* world=2 //' | sed 's/^/the old rank 0 logged: /'
  echo "in the run directory: $(kubectl -n $NS exec "$(pod_of term 0)" -- sh -c 'ls /ckpt/term | tr "\n" " "; echo "(latest: $(cat /ckpt/term/latest))"')"
  wait_more term 12
done
drill_end term

echo '## step 18: Kueue '"$KUEUE_V"', with the Job, JobSet and TrainJob integrations (the TrainJob CRD exists, so Kueue can register it)'
cat >kueue-values.yaml <<YAML
controllerManager:
  manager:
    image:
      tag: $KUEUE_TAG
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job", "jobset.x-k8s.io/jobset", "trainer.kubeflow.org/trainjob"]}
YAML
run <<'CMD'
helm install kueue "kueue-$KUEUE_V.tgz" -n "$KQNS" --wait --timeout 5m -f kueue-values.yaml 2>&1 | grep -E '^(NAME|NAMESPACE|STATUS)'
kubectl -n "$KQNS" rollout status deploy/kueue-controller-manager --timeout=180s
kubectl -n "$KQNS" get configmap kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' | grep -A4 'integrations'
CMD
cat >queues.yaml <<YAML
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p12-21-default}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p12-21-cq}
spec:
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}
  preemption: {withinClusterQueue: LowerPriority}
  resourceGroups:
    - coveredResources: [cpu, memory]
      flavors:
        - name: p12-21-default
          resources: [{name: cpu, nominalQuota: 1500m}, {name: memory, nominalQuota: 4Gi}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: p12-21-lq, namespace: $NS}
spec: {clusterQueue: p12-21-cq}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-21-low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: p12-21-high}
value: 1000
YAML
wait_until 180 eval 'kubectl apply -f queues.yaml'
run <<'CMD'
kubectl apply -f queues.yaml
kubectl get clusterqueue p12-21-cq
CMD
cat >urgent.yaml <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: urgent
  namespace: $NS
  labels: {kueue.x-k8s.io/queue-name: p12-21-lq, kueue.x-k8s.io/priority-class: p12-21-high}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: urgent
          image: $BUSYBOX
          command: [sleep, "30"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: "1", memory: 64Mi}, limits: {memory: 128Mi}}
YAML
cat >trainjob-q.yaml <<YAML
apiVersion: trainer.kubeflow.org/v1alpha1
kind: TrainJob
metadata:
  name: queued
  namespace: $NS
  labels: {kueue.x-k8s.io/queue-name: p12-21-lq, kueue.x-k8s.io/priority-class: p12-21-low}
spec:
  runtimeRef: {name: torch-cpu, apiGroup: trainer.kubeflow.org, kind: TrainingRuntime}
  trainer:
    image: $IMG
    numNodes: 2
    numProcPerNode: 1
    command: [torchrun, /app/train.py]
    args: [--run-dir, /ckpt/queued, --steps, "400", --ckpt-every, "10", --step-sleep, "0.3"]
YAML

echo '## step 19: a low-priority TrainJob is admitted through the queue and trains; then a high-priority Job needs the quota and preempts it'
wait_until 120 eval 'kubectl apply -f trainjob-q.yaml'
wl() { kubectl -n $NS get workloads -o json | jq -r --arg o "$1" '.items[] | select(.metadata.ownerReferences[0].name == $o) | "\(.metadata.ownerReferences[0].kind)/\(.metadata.ownerReferences[0].name) priority=\(.spec.priority): " + ([.status.conditions[]? | select(.status == "True") | .type + "(" + .reason + ")"] | join(" "))'; }
evicted() { kubectl -n $NS get workloads -o json | jq -e --arg o queued '[.items[] | select(.metadata.ownerReferences[0].name == $o) | .status.conditions[]? | select(.type == "Evicted" and .status == "True")] | length > 0'; }
wait_until 240 eval '[ "$(step_of "$(tj0 queued)")" -ge 25 ] 2>/dev/null'
p0=$(tj0 queued)
echo "--- the footprint with Kueue, Trainer, JobSet and both ranks running"
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
docker exec "$W" crictl stats -o json 2>/dev/null | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p12-21")) | "\(.attributes.labels["io.kubernetes.pod.name"]) \(.attributes.metadata.name) \((.memory.workingSetBytes.value | tonumber) / 1048576 | floor) MiB"' | awk '{print; t += $3} END {print "working set of these Pods, in total: " t " MiB"}'
wl queued
CMD
last=$(step_of "$p0"); tk=$(now)
echo "--- the urgent Job is submitted at rank 0's step $last"
kubectl apply -f urgent.yaml >/dev/null
wait_until 120 evicted
wait_until 90 eval '[ -z "$(kubectl -n $NS get pods -l jobset.sigs.k8s.io/jobset-name=queued -o name)" ]'
run <<'CMD'
wl queued
wl urgent
kubectl -n "$NS" get trainjob queued -o jsonpath='suspend={.spec.suspend}{"\n"}'
kubectl -n "$NS" get pods -l jobset.sigs.k8s.io/jobset-name=queued -o name | wc -l
CMD
wait_until 180 eval '[ "$(kubectl -n $NS get job urgent -o jsonpath="{.status.succeeded}")" = 1 ]'
wait_until 240 eval '[ -n "$(tj0 queued)" ] && kubectl -n $NS logs "$(tj0 queued)" 2>/dev/null | grep -q " step="'
R=$(kubectl -n $NS logs "$(tj0 queued)" | grep -m1 -E 'resumed|start step=0')
run <<'CMD'
wl queued
echo "$R" | sed 's/^t=[0-9.]* //'
CMD
echo "preempted at step $last; resumed at step $(echo "$R" | sed -E 's/.*(resumed step|start step)=([0-9]+).*/\2/'): the steps since the last checkpoint were lost (this run has no SIGTERM flush)"

echo '## step 20: the footprint at the end, and the volume'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$CLUSTER-control-plane" "$W"
cat /proc/pressure/memory 2>/dev/null || echo "(no /proc/pressure/memory on this host)"
docker exec "$W" du -sh /var/local-path-provisioner
docker image inspect "$IMG" --format 'training image {{.Size}} bytes'
CMD
echo "## step 21: clean up (the cluster, the image and the work directory go with the script)"
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
