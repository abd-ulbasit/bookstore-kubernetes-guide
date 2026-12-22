#!/usr/bin/env bash
# Appendix G gauntlet, recording pack delivery-a: scenarios 33 to 36 of the
# delivery pack (Helm, an image that cannot be pulled, Kustomize, Terraform).
# Tier A (kind).
#
# What it shows. It sets up the delivery pack with scenarios 33, 34, 35 and 36
# and runs the whole loop on each: inject, the symptom, a check that must say
# "not fixed", the fix as a reader types it, a check that must say "fixed", and
# a reset that must end in "known-good: ok". The fixes in this file are the
# answers the appendix prints; g-gauntlet.sh, lib.sh, base.sh and the scenario
# file g-gauntlet/delivery-a.sh contain no fix. The steps that fail on purpose
# are labelled: the Helm upgrade of scenario 33 (it fails by design, with a tag
# that does not exist), the image of scenario 34, the patch of scenario 35 and
# the hand edit of scenario 36 are the deliberate faults, and every check before
# a fix is expected to say "not fixed". After the four scenarios it plays the
# other accepted fix for 34 (a rollout undo), shows that check refuses the
# wrong way to silence scenario 36 (the code edited to the old policy version
# to match the cluster) and gives up on 33, 35 and 36 with a reset and no fix,
# to show that each reset works from a broken or a fixed state.
#
# What it creates. Its own kind cluster, pg-gauntlet (one control plane and one
# worker, the Pod Security default of examples/security-lab/kind/), in a state
# directory of its own under the home directory, so no cluster of yours is
# touched. The harness refuses to run if a cluster of that name exists and
# checks that the only kubectl context is kind-pg-gauntlet. Namespaces g-base,
# g-s33, g-s34 and g-s35, restricted, each with a ServiceAccount that mounts no
# token and a default-deny NetworkPolicy with allows for DNS and the namespace,
# and g-s36-managed, which Terraform makes (restricted, no Pod runs in it). The
# Helm chart, the Kustomize files and the Terraform root with its local state
# file are under the state directory, which is removed at the end. The cluster
# is deleted at the end and again on exit. Nothing here reaches a cloud account.
#
# The cluster. etcd runs with unsafe-no-fsync: the lab cluster is disposable and
# a runner's disk is slow, so the fsync is skipped. Never set it on a cluster
# whose data you need.
#
# Tools. kind v0.33.0, kubectl v1.37.2, Helm v3.22.2 and Terraform 1.14.8 are
# downloaded at a pinned release and checked against the SHA-256 their projects
# publish before they are used; a mismatch stops this script. The Terraform
# kubernetes provider 3.6.0 is held to the SHA-256 of its release archive by a
# lock file. Third-party images are pinned by digest. Docker, curl and python3
# are taken from the machine. The scenarios need internet access for those
# downloads and for the pause image. The pull error of scenario 34 and the
# Terraform output are piped through g_hide_public_ips where they could carry a
# public address; nothing else is edited.
#
# It runs docker exec on nodes, so it refuses a remote Docker engine.
set +e

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
H="$here/g-gauntlet.sh"
export G_HOME; G_HOME=$(mktemp -d "$HOME/.g-gauntlet-rec.XXXXXX") || exit 2
trap 'bash "$H" teardown >/dev/null 2>&1; rm -rf "$G_HOME"' EXIT
g_env
# Helm and Terraform keep their own files under the state directory, as the harness does.
export HELM_CONFIG_HOME="$G_HOME/work/helm/config" HELM_CACHE_HOME="$G_HOME/work/helm/cache" HELM_DATA_HOME="$G_HOME/work/helm/data"
export CHECKPOINT_DISABLE=1
FAILS=0

# h ARGS...: print and run one harness command, print its exit code and a blank line.
h() { printf '$ g-gauntlet.sh %s\n' "$*"; bash "$H" "$@" 2>&1; local rc=$?; echo "(exit $rc)"; echo; return $rc; }

fix_33() {
  g_each <<'CMD'
helm history ci-app -n g-s33
kubectl -n g-s33 get pods
CMD
  g_each <<'CMD'
helm rollback ci-app 1 -n g-s33 --wait
helm history ci-app -n g-s33
CMD
  g_say "The chart carries the good tag in its own values, so the upgrade without --set returns to them. --atomic rolls the upgrade back by itself if it fails."
  g_run <<'CMD'
helm upgrade ci-app "$(dirname "$KUBECONFIG")/work/33/ci-app" -n g-s33 --atomic --timeout 60s
CMD
  g_each <<'CMD'
helm history ci-app -n g-s33
kubectl -n g-s33 rollout status deploy/ci-app --timeout=60s
CMD
}

fix_34() {
  g_each <<'CMD' | g_hide_public_ips
kubectl -n g-s34 get deploy ci-runner -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n g-s34 rollout history deploy/ci-runner
CMD
  g_run <<'CMD'
kubectl -n g-s34 set image deploy/ci-runner runner=registry.k8s.io/pause:3.10.1@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
CMD
  g_run <<'CMD'
kubectl -n g-s34 rollout status deploy/ci-runner --timeout=90s
CMD
}

fix_35() {
  g_each <<'CMD'
(cd "$(dirname "$KUBECONFIG")/work/35" && diff <(kubectl kustomize base) <(kubectl kustomize overlay))
(cd "$(dirname "$KUBECONFIG")/work/35" && grep -rn 'name: catalog' base overlay)
CMD
  g_say "The patch names a Deployment, catalog, that the base no longer has. Point it at catalog-api."
  g_run <<'CMD'
(cd "$(dirname "$KUBECONFIG")/work/35" && cat > overlay/kustomization.yaml <<'EOF'
resources:
  - ../base
namespace: g-s35
patches:
  - target: {kind: Deployment, name: catalog-api}
    patch: |-
      - op: replace
        path: /spec/replicas
        value: 3
EOF
)
CMD
  g_each <<'CMD'
(cd "$(dirname "$KUBECONFIG")/work/35" && kubectl kustomize overlay | grep replicas)
kubectl apply -k "$(dirname "$KUBECONFIG")/work/35/overlay"
kubectl -n g-s35 rollout status deploy/catalog-api --timeout=90s
kubectl -n g-s35 get deploy catalog-api
CMD
}

fix_36() {
  g_say "The code says restricted and the cluster says something else. The code is right, so the apply puts the label back."
  g_each <<'CMD'
kubectl get ns g-s36-managed --show-labels
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" apply -auto-approve -input=false -no-color
terraform -chdir="$(dirname "$KUBECONFIG")/work/36/tf" plan -detailed-exitcode -input=false -no-color; echo "exit code: $?"
kubectl get ns g-s36-managed --show-labels
CMD
}

# scenario N: inject, check before the fix (must say not fixed), the fix, check, reset.
scenario() {
  local n=$1
  if [ "$SECONDS" -gt 2100 ]; then echo "skipped: scenario $n (time budget)"; FAILS=$((FAILS+1)); return; fi
  echo "## scenario $n: inject"
  g_timer_start
  h inject "$n" || { FAILS=$((FAILS+1)); return; }
  g_timer_lap "scenario $n fault and symptom"
  echo "## scenario $n: check before the fix (expected: not fixed)"
  h check "$n"; [ $? -eq 1 ] || { echo "FAILED: a check passed before any fix"; FAILS=$((FAILS+1)); }
  echo "## scenario $n: the fix"
  g_timer_start
  "fix_$(printf %02d "$n")"
  echo "## scenario $n: check"
  h check "$n" || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n fixed"
  echo "## scenario $n: reset"
  g_timer_start
  h reset || FAILS=$((FAILS+1))
  g_timer_lap "scenario $n reset"
}

echo '## step 1: the machine'
g_each <<'CMD'
uname -srm
getconf _NPROCESSORS_ONLN
awk '/MemTotal/ {printf "%.0f GiB of memory\n", $2/1048576}' /proc/meminfo
docker version --format 'Docker {{.Server.Version}}'
CMD

echo '## step 2: set up the delivery pack with scenarios 33 to 36 (kind, kubectl, Helm and Terraform are downloaded and checked here)'
g_timer_start
printf '$ g-gauntlet.sh setup delivery 33 34 35 36\n'
bash "$H" setup delivery 33 34 35 36
rc=$?
echo "(exit $rc)"; echo
# A failed checksum or a failed setup stops the script before anything is used.
[ "$rc" -eq 0 ] && g_tool_ok kind && g_tool_ok kubectl && [ -x "$G_HOME/bin/helm" ] && [ -x "$G_HOME/bin/terraform" ] || { echo "setup failed or a tool did not pass its checksum: stopping"; exit 2; }
g_timer_lap "setup"

echo '## step 3: the tools that are in use, and the checks the set-up made on Helm and Terraform'
g_each <<'CMD'
kind version
kubectl version --client | head -1
cat "$G_HOME/work/delivery-a-tools.txt"
helm version --short
terraform version | head -1
kubectl config get-contexts -o name
kubectl get nodes
CMD
h list

scenario 33
scenario 34
scenario 35
scenario 36

echo '## scenario 34 again: the other fix, an undo of the rollout'
h inject 34 || FAILS=$((FAILS+1))
g_run <<'CMD'
kubectl -n g-s34 rollout undo deploy/ci-runner
CMD
h check 34 || FAILS=$((FAILS+1))
h reset || FAILS=$((FAILS+1))

echo '## scenario 36 again: the code is changed to the old policy version to match the cluster (expected: not fixed, because the drift is silenced by weakening the namespace)'
h inject 36 || FAILS=$((FAILS+1))
g_run <<'CMD'
(cd "$(dirname "$KUBECONFIG")/work/36/tf" && sed -i.bak 's|"pod-security.kubernetes.io/enforce-version" = "latest"|"pod-security.kubernetes.io/enforce-version" = "v1.25"|' main.tf && rm main.tf.bak && terraform apply -auto-approve -input=false -no-color | tail -n 2)
CMD
h check 36; [ $? -eq 1 ] || { echo "FAILED: a check passed after the namespace was weakened"; FAILS=$((FAILS+1)); }
h reset || FAILS=$((FAILS+1))

echo '## give up: inject each scenario and reset it without a fix'
for n in 33 35 36; do
  h inject "$n" >/dev/null 2>&1 || FAILS=$((FAILS+1))
  echo "## scenario $n: reset without a fix"
  h reset || FAILS=$((FAILS+1))
done

echo '## the footprint, then cleanup'
g_footprint
echo "checks failed: $FAILS"
echo "the lab ran for $((SECONDS/60)) minutes"
echo
printf '$ g-gauntlet.sh teardown\n'
bash "$H" teardown
echo
leftover=$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | wc -l | tr -d ' ')
g_check 'no pg-gauntlet container is left' test "$leftover" = 0
g_check 'the state directory is gone' test ! -e "$G_HOME"
[ "$G_FAILS" -eq 0 ] || FAILS=$((FAILS+1))
exit $((FAILS > 0))
