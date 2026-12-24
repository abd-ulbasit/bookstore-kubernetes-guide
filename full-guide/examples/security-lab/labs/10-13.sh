#!/usr/bin/env bash
# Chapter 10.13: an infrastructure repository run by a team. Tier A (kind).
#
# What it shows, with no cloud account and no emulator: the flow "plan on a
# pull request, approve, apply the approved plan" and the ways it fails, each
# with the recovery. Terraform 1.14.8 manages a ConfigMap, a Secret and a volume
# claim from examples/infra-repo/, with state in a Secret and the lock in a
# Lease (the kubernetes backend).
#   step 1  a plan identity and an apply identity; what "read only" can read
#   step 2  apply the reviewed plan and no other; stale plans
#   step 3  two applies at once
#   step 4  an apply killed half way: a lock and an orphaned object
#   step 5  a hand edit: detect, revert, adopt; what ignore_changes hides
#   step 6  lost state: recover from an exported copy, and without one
#   step 7  a plan that destroys a volume; prevent_destroy
#   step 8  what a saved plan file holds
#   step 9  the acceptance checks of the "Rebuild it" wrapper
#
# The pull request, the approval and the apply are functions of this script, in
# one run: a CI runner's cluster ends with its job, so nothing here can hand a
# plan from one job to another. The GitHub side is cited in the chapter.
#
# Runs only against a kind cluster you own: the kubectl context must start with
# kind-. It creates the namespaces p10-13-ci, p10-13-dev, p10-13-prod,
# p10-13-state-dev and p10-13-state-prod, all labelled restricted, and deletes
# them on exit. Only step 7 runs a Pod. It runs docker only to read the node
# container's memory. Every secret value here is made up. Nothing reaches a
# cloud. Terraform is downloaded at a pinned release and checked against the
# published SHA-256; the provider is checked against the committed lock file.
#
# LAB_ONLY="3 4" runs the set-up and then only those steps.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

SUMMARY=${LAB_SUMMARY:-/dev/null}
fails=0
# check DESCRIPTION COMMAND...: record one result line, count a failure.
check() {
  local desc=$1; shift
  if "$@"; then
    echo "check ok: $desc"; echo "ok: $desc" >>"$SUMMARY"
  else
    echo "CHECK FAILED: $desc"; echo "FAILED: $desc" >>"$SUMMARY"; fails=$((fails + 1))
  fi
  echo
}
die() { echo "stopping: $1" >&2; exit 2; }
# said FILE TEXT: the captured output of a command holds TEXT.
said() { grep -q -- "$2" "$1"; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC=$REPO/full-guide/examples/infra-repo
[ -f "$SRC/envs/dev/main.tf" ] || die "not in the repository: $REPO"
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) die "kubectl context '${ctx:-none}' is not a kind cluster" ;; esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl unzip jq; do command -v "$t" >/dev/null 2>&1 || die "$t is not installed"; done

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin plugin-cache
export PATH="$work/bin:$PATH" TF_PLUGIN_CACHE_DIR="$work/plugin-cache" TF_IN_AUTOMATION=1 TF_INPUT=0
NAMESPACES="p10-13-dev p10-13-prod p10-13-state-dev p10-13-state-prod p10-13-ci"
STATE_NS=p10-13-state-dev
ENV_NS=p10-13-dev
LOCK=lock-tfstate-default-bookstore
ROOT=$work/repo/envs/dev
MODULE=$work/repo/modules/app/main.tf
bg=""
cleanup() {
  [ -n "$bg" ] && kill -9 "$bg" 2>/dev/null
  kubectl delete ns $NAMESPACES --ignore-not-found --wait=false >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Set-up: Terraform, the namespaces and identities, one kubeconfig per identity
# ---------------------------------------------------------------------------
TF_V=1.14.8
TF_FIXED=1.15.0 # step 5 repeats one check with the release that fixes it
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) plat=linux_amd64; sha=56a5d12f47cbc1c6bedb8f5426ae7d5df984d1929572c24b56f4c82e9f9bf709
    sha_fixed=dcd4b31225dd960404f744315c0c3823a7deeda43bca0256a17fc762092d7e1b ;;
  Linux-aarch64|Linux-arm64) plat=linux_arm64; sha=c953171cde6b25ca0448c3b29a90d2f46c0310121e18742ec8f89631768e770c
    sha_fixed=7d9b8ab81790771b5c872c06a8982bc25b66971928dccb244fe0a41e2451770a ;;
  Darwin-arm64) plat=darwin_arm64; sha=5593670a2d42323847bfb216db17c73a44df201a62f7587928bae16adeabba23
    sha_fixed=f2e52766a58f1e26e83200b4b4e5fe813c827786d20fa7aa01d9bcc1e9918b26 ;;
  *) die "no pinned Terraform download for this platform" ;;
esac
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

echo '## step 0: Terraform at a pinned release, two environments, two identities each'
curl -fsSL --retry 3 -o tf.zip "https://releases.hashicorp.com/terraform/${TF_V}/terraform_${TF_V}_${plat}.zip" || die "download failed"
[ "$(sha256_of tf.zip)" = "$sha" ] || { rm -f tf.zip; die "SHA-256 mismatch for terraform $TF_V"; }
echo "verified terraform_${TF_V}_${plat}.zip sha256 $sha"
unzip -oq tf.zip terraform -d bin || die "unzip"
curl -fsSL --retry 3 -o tf-fixed.zip "https://releases.hashicorp.com/terraform/${TF_FIXED}/terraform_${TF_FIXED}_${plat}.zip" || die "download failed"
[ "$(sha256_of tf-fixed.zip)" = "$sha_fixed" ] || { rm -f tf-fixed.zip; die "SHA-256 mismatch for terraform $TF_FIXED"; }
echo "verified terraform_${TF_FIXED}_${plat}.zip sha256 $sha_fixed"
unzip -oq tf-fixed.zip terraform -d fixed-bin || die "unzip"
run <<'CMD'
terraform version | head -1; kubectl version 2>/dev/null | grep -E '^(Client|Server)'
CMD

# A rerun must not find namespaces still terminating.
kubectl delete ns $NAMESPACES --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1
run <<'CMD'
for e in dev prod; do kubectl apply -f "$SRC/bootstrap/$e.yaml" | grep -cE 'created|unchanged|configured' | sed "s/^/$e: objects applied: /"; done
CMD

# One kubeconfig per CI identity, each with a one-hour token.
server=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >ca.crt
for who in plan-dev apply-dev; do
  k="kubectl config --kubeconfig=$work/$who.kubeconfig"
  $k set-cluster lab --server="$server" --certificate-authority=ca.crt --embed-certs=true >/dev/null
  $k set-credentials "$who" --token="$(kubectl create token "$who" -n p10-13-ci --duration=1h)" >/dev/null
  $k set-context "$who" --cluster=lab --user="$who" >/dev/null
  $k use-context "$who" >/dev/null || die "kubeconfig for $who"
done
# as IDENTITY COMMAND...: run a command as one CI identity. Terraform's backend
# and provider and kubectl all take the file from these two variables.
as() { local who=$1; shift; KUBE_CONFIG_PATH="$work/$who.kubeconfig" KUBECONFIG="$work/$who.kubeconfig" "$@"; }

export TF_VAR_db_password="made-up-lab-password-1013"

# init DIR: fails closed when a provider does not match the committed lock file.
init() { (cd "$1" && as apply-dev terraform init -no-color -lockfile=readonly >"$work/init.log" 2>&1) || { cat "$work/init.log" >&2; die "terraform init"; }; }

# fresh: an empty dev environment, a fresh checkout and one successful apply, so
# that every step starts from the same place whatever ran before it.
fresh() {
  [ -n "$bg" ] && { kill -9 "$bg" 2>/dev/null; bg=""; }
  cd "$work" || die "cd"
  kubectl -n $STATE_NS delete secret,lease --all >/dev/null 2>&1
  kubectl -n $ENV_NS delete job,pod --all --wait=true >/dev/null 2>&1
  kubectl -n $ENV_NS delete pvc --all --wait=true --timeout=120s >/dev/null 2>&1
  kubectl -n $ENV_NS delete secret --all >/dev/null 2>&1
  kubectl -n $ENV_NS delete cm settings flags --ignore-not-found >/dev/null 2>&1
  rm -rf repo && cp -R "$SRC" repo && rm -rf repo/envs/*/.terraform
  init "$ROOT"
  cd "$ROOT" || die "cd"
  as apply-dev terraform apply -no-color -auto-approve >"$work/fresh.log" 2>&1 || { cat "$work/fresh.log" >&2; die "baseline apply"; }
}

# add_after FILE REGEX TEXT: TEXT on new lines below the first matching line.
add_after() {
  awk -v re="$2" -v text="$3" '{print} !done && $0 ~ re {print text; done=1}' "$1" >"$1.new" && mv "$1.new" "$1"
}
# drop_claim: remove the whole orders claim from the module.
drop_claim() {
  awk '/^resource "kubernetes_persistent_volume_claim_v1"/ {skip=1} !skip {print} skip && /^}/ {skip=0}' \
    "$MODULE" >"$MODULE.new" && mv "$MODULE.new" "$MODULE"
}
# set_level VALUE: the "pull request": change one default in the module.
set_level() {
  sed "s/default = \"[a-z]*\"/default = \"$1\"/" "$MODULE" >"$MODULE.new" && mv "$MODULE.new" "$MODULE"
}
# The three jobs of the flow. The approval is the SHA-256 of the plan file.
plan_job() { as plan-dev terraform plan -no-color -lock=false -out="$1" | grep -E '^Plan:|^No changes|Error'; }
approve() { sha256_of "$1" >approval; echo "approved: $1 sha256 $(cut -c1-16 approval)..."; }
apply_job() {
  echo "$(cat approval)  $1" | sha256sum -c - 2>&1 || { echo "refused: this is not the approved plan"; return 3; }
  as apply-dev terraform apply -no-color "$1" 2>&1 | grep -E '^Apply complete|^Error|stale'
  return "${PIPESTATUS[0]}"
}
command -v sha256sum >/dev/null 2>&1 || { sha256sum() { shasum -a 256 "$@"; }; }

# One line per managed object with its UID: the proof that nothing was recreated.
uids() {
  kubectl -n $ENV_NS get cm/settings secret/db pvc/orders "$@" \
    -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.uid}{"\n"}{end}'
}
live() { kubectl -n $ENV_NS get cm settings -o jsonpath='log_level={.data.log_level} page_size={.data.page_size}{"\n"}'; }
lock_id() { kubectl -n $STATE_NS get lease $LOCK -o jsonpath='{.spec.holderIdentity}'; }

# ---------------------------------------------------------------------------
step_1() {
echo '## step 1: two identities, and what the read-only one can read'
echo 'prediction: the plan identity can plan, cannot change anything, and can read every secret value of its environment.'
fresh
run <<'CMD'
for who in plan-dev apply-dev; do
  for q in "get secrets -n p10-13-state-dev" "update secrets -n p10-13-state-dev" "create leases.coordination.k8s.io -n p10-13-state-dev" "get secrets -n p10-13-dev" "patch configmaps -n p10-13-dev" "get secrets -n p10-13-state-prod"; do
    printf '%-9s %-55s %s\n' "$who" "$q" "$(kubectl auth can-i $q --as=system:serviceaccount:p10-13-ci:$who)"
  done
done
CMD
set_level warn
echo '## step 1b: the plan job: a pull request changes log_level, the plan identity plans it'
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false -out=pr.tfplan | grep -E 'will be|log_level|^Plan:'
CMD
echo '## step 1c: deliberate: the plan identity tries to apply, with the lock and without it'
run <<'CMD'
as plan-dev terraform apply -no-color pr.tfplan 2>&1 | tee "$work/r1.log" | grep -A3 -E '^Error' | grep -v '^ *$' | cut -c1-200
CMD
run <<'CMD'
as plan-dev terraform apply -no-color -lock=false pr.tfplan 2>&1 | tee "$work/r2.log" | grep -E '^Error|forbidden' | cut -c1-200
CMD
check "the lock is refused to the plan identity" bash -c "tr '\n' ' ' <'$work/r1.log' | grep -q 'leases.coordination.k8s.io.*forbidden'"
check "the change itself is refused without the lock" said "$work/r2.log" 'forbidden'
check "the cluster still has log_level=info" test "$(live)" = "log_level=info page_size=20"
echo '## step 1d: the same identity reads the state, and the value inside it'
run <<'CMD'
as plan-dev kubectl -n p10-13-state-dev get secret tfstate-default-bookstore -o jsonpath='{.data.tfstate}' | base64 -d | gunzip |
  jq -r '.resources[] | select(.type == "kubernetes_secret_v1") | "from state: password=\(.instances[0].attributes.data.password)"'
CMD
run <<'CMD'
as plan-dev kubectl -n p10-13-dev get secret db -o jsonpath='{.data.password}' | base64 -d; echo
CMD
echo '## step 1e: deliberate: the dev plan identity asks for the prod state'
run <<'CMD'
as plan-dev kubectl -n p10-13-state-prod get secrets 2>&1 | cut -c1-200
CMD
}

# ---------------------------------------------------------------------------
step_2() {
echo '## step 2: the reviewed plan is what is applied'
echo 'prediction: a second plan is refused by its hash, a stale plan by Terraform; a hand edit does not make a plan stale.'
fresh
set_level warn
echo '## step 2a: the plan job, and a reviewer approves that file by its SHA-256'
run <<'CMD'
plan_job a.tfplan; approve a.tfplan
CMD
echo '## step 2b: deliberate: another commit is planned and offered to the apply job under the old approval'
set_level debug
run <<'CMD'
plan_job b.tfplan; apply_job b.tfplan; echo "apply job exit=$?"
CMD
check "the unapproved plan changed nothing" test "$(live)" = "log_level=info page_size=20"
echo '## step 2c: deliberate: b is approved and applied first, then the older approved a'
run <<'CMD'
approve b.tfplan; apply_job b.tfplan; echo "apply job exit=$?"
CMD
run <<'CMD'
approve a.tfplan; apply_job a.tfplan | tee "$work/stale.log"; echo "apply job exit=${PIPESTATUS[0]}"
CMD
check "Terraform refuses the stale plan" said "$work/stale.log" 'Saved plan is stale'
check "the newer value survived" test "$(live)" = "log_level=debug page_size=20"
echo '## step 2d: what stale does not see: a hand edit after the plan, before the apply'
set_level error
run <<'CMD'
plan_job c.tfplan; approve c.tfplan
CMD
run <<'CMD'
kubectl -n p10-13-dev patch configmap settings --type=merge -p '{"data":{"log_level":"trace","page_size":"50"}}'; live
CMD
run <<'CMD'
apply_job c.tfplan; echo "apply job exit=$?"; live
CMD
check "the approved plan overwrote the hand-edited key and left the other" test "$(live)" = "log_level=error page_size=50"
}

# ---------------------------------------------------------------------------
step_3() {
echo '## step 3: two applies at once'
echo 'prediction: the second is refused at the lock; if it waits for the lock instead, its plan is then stale.'
fresh
cat >slow.tf <<'HCL'
# Lab only: keeps the first apply running long enough for a second one.
resource "terraform_data" "slow" {
  provisioner "local-exec" {
    command = "sleep 45"
  }
}
HCL
set_level warn
run <<'CMD'
plan_job first.tfplan
CMD
set_level debug
run <<'CMD'
plan_job second.tfplan
CMD
echo '## step 3a: the first apply starts and holds the lock'
as apply-dev terraform apply -no-color first.tfplan >first.log 2>&1 &
bg=$!
for _ in $(seq 1 60); do [ -n "$(lock_id 2>/dev/null)" ] && break; sleep 1; done
run <<'CMD'
kubectl -n p10-13-state-dev get lease lock-tfstate-default-bookstore -o json |
  jq '{holderIdentity: .spec.holderIdentity, lockInfo: (.metadata.annotations["app.terraform.io/lock-info"] | fromjson)}'
CMD
echo '## step 3b: deliberate: a second apply while the first runs'
run <<'CMD'
as apply-dev terraform apply -no-color second.tfplan 2>&1 | tee "$work/locked.log" | grep -E '^Error|ID:|Operation:|Who:'
CMD
check "the second apply met the lock" said "$work/locked.log" 'Error acquiring the state lock'
echo '## step 3c: deliberate: the same apply, told to wait for the lock'
run <<'CMD'
as apply-dev terraform apply -no-color -lock-timeout=180s second.tfplan 2>&1 | tee "$work/waited.log" | grep -E '^Error|stale|^Apply complete'
CMD
wait "$bg"; bg=""
run <<'CMD'
grep -E '^Apply complete|^Error' first.log; live
CMD
check "after waiting, the second plan was stale" said "$work/waited.log" 'Saved plan is stale'
check "only the first apply changed the cluster" test "$(live)" = "log_level=warn page_size=20"
}

# ---------------------------------------------------------------------------
step_4() {
echo '## step 4: an apply killed half way'
echo 'prediction: the lock stays with no process behind it, and the object the apply had created is not in the state.'
fresh
# The pull request adds a claim and forgets wait_until_bound = false, so the
# apply waits for a binding that will not come.
cat >exports.tf <<'HCL'
resource "kubernetes_persistent_volume_claim_v1" "exports" {
  metadata {
    name      = "exports"
    namespace = "p10-13-dev"
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "32Mi"
      }
    }
  }
}
HCL
run <<'CMD'
plan_job half.tfplan; approve half.tfplan
CMD
echo '## step 4a: deliberate: the apply job is killed with SIGKILL while it waits'
KUBE_CONFIG_PATH="$work/apply-dev.kubeconfig" terraform apply -no-color half.tfplan >half.log 2>&1 &
bg=$!
for _ in $(seq 1 60); do kubectl -n $ENV_NS get pvc exports >/dev/null 2>&1 && break; sleep 1; done
sleep 25
apply_pid=$bg
plugin_pids=$(pgrep -P "$apply_pid")
check "the provider plugin was seen while the apply ran" test -n "$plugin_pids"
run <<'CMD'
kill -9 "$apply_pid"; sleep 10
grep -E 'Creating|Still creating|complete' half.log | head -4
kill -0 "$apply_pid" 2>/dev/null && echo 'terraform: running' || echo 'terraform: no process'
for p in $plugin_pids; do kill -0 "$p" 2>/dev/null && echo 'provider plugin: still running' || echo 'provider plugin: no process'; done
CMD
wait "$bg" 2>/dev/null; bg=""
echo '## step 4b: what is left: the object, the state and the lock'
run <<'CMD'
kubectl -n p10-13-dev get pvc exports
as apply-dev terraform state list
CMD
check "the claim exists in the cluster" kubectl -n $ENV_NS get pvc exports -o name
check "the claim is not in the state" bash -c "! KUBE_CONFIG_PATH='$work/apply-dev.kubeconfig' terraform state list | grep -q exports"
echo '## step 4c: deliberate: the next run meets a lock nobody holds'
run <<'CMD'
as apply-dev terraform plan -no-color 2>&1 | tee "$work/orphan.log" | grep -E '^Error|ID:|Operation:|Who:|Created:'
CMD
check "the lock is still held" said "$work/orphan.log" 'Error acquiring the state lock'
echo '## step 4d: read who held it, check that process is gone, unlock by id'
run <<'CMD'
kubectl -n p10-13-state-dev get lease lock-tfstate-default-bookstore -o json |
  jq -r '.metadata.annotations["app.terraform.io/lock-info"] | fromjson | "Who=\(.Who) Operation=\(.Operation) Created=\(.Created) ID=\(.ID)"'
echo "this host: $(uname -n)"
kill -0 "$apply_pid" 2>/dev/null && echo "pid $apply_pid is alive" || echo "pid $apply_pid is gone"
CMD
for p in $plugin_pids; do kill -0 "$p" 2>/dev/null && { echo 'the orphaned provider plugin is stopped by hand before the unlock'; kill -9 "$p"; }; done
echo '## step 4e: deliberate: a wrong id is refused, the id from the Lease works'
run <<'CMD'
as apply-dev terraform force-unlock -force 00000000-0000-0000-0000-000000000000 2>&1 | grep -E 'does not match|Failed'
CMD
run <<'CMD'
id=$(lock_id); as apply-dev terraform force-unlock -force "$id" | head -1
CMD
check "no holder is left on the Lease" test -z "$(lock_id)"
before=$(uids pvc/exports)
echo '## step 4f: deliberate: apply again without repairing the state'
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve 2>&1 | tee "$work/again.log" | grep -E '^Plan:|^Error|^Apply complete'
CMD
check "the second apply fails on the existing name" said "$work/again.log" 'already exists'
echo '## step 4g: import the object, and fix the cause in the same change'
add_after exports.tf '^resource ' '  wait_until_bound = false\n' 
cat >imports.tf <<'HCL'
import {
  to = kubernetes_persistent_volume_claim_v1.exports
  id = "p10-13-dev/exports"
}
HCL
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve 2>&1 | grep -E 'will be|^Plan:|^Error|^Apply complete'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
CMD
rm imports.tf
after=$(uids pvc/exports)
run <<'CMD'
echo "$before" >"$work/uids.before"; echo "$after" >"$work/uids.after"
paste -d' ' "$work/uids.before" <(cut -d' ' -f2 "$work/uids.after") | awk '{print $1, "before", substr($2,1,8), "after", substr($3,1,8)}'
CMD
check "no object was recreated" test "$before" = "$after"
}

# ---------------------------------------------------------------------------
# drift: the scheduled check, with the exit code beside what the plan JSON
# lists as changed outside Terraform. changed: that count alone.
drift() {
  as plan-dev terraform plan -no-color -lock=false -refresh-only -detailed-exitcode -out="$work/drift.tfplan" >"$work/drift.log" 2>&1
  local rc=$?
  grep -E '^ +~ +"(log_level|page_size)"|^Error' "$work/drift.log"
  echo "refresh-only plan exit=$rc, objects in resource_drift: $(changed)"
}
changed() { terraform show -json "$work/drift.tfplan" | jq '.resource_drift // [] | length'; }
# drift_fixed: the same check with Terraform $TF_FIXED, on a copy of the
# checkout that accepts that version. It only plans; the state is not written.
drift_fixed() {
  local d=$work/fixed
  rm -rf "$d" && cp -R "$work/repo" "$d" && rm -rf "$d"/envs/*/.terraform
  sed "s/required_version = \"$TF_V\"/required_version = \"$TF_FIXED\"/" "$d/envs/dev/main.tf" >"$d/main.new" && mv "$d/main.new" "$d/envs/dev/main.tf"
  ( cd "$d/envs/dev" || exit 1
    as plan-dev "$work/fixed-bin/terraform" init -no-color -lockfile=readonly >"$work/fixed.log" 2>&1 || { cat "$work/fixed.log"; exit 1; }
    as plan-dev "$work/fixed-bin/terraform" plan -no-color -lock=false -refresh-only -detailed-exitcode -out="$work/fixed.tfplan" >"$work/fixed.log" 2>&1
    rc=$?
    echo "Terraform $TF_FIXED: refresh-only plan exit=$rc, objects in resource_drift: $("$work/fixed-bin/terraform" show -json "$work/fixed.tfplan" | jq '.resource_drift // [] | length')"
    echo "$rc" >"$work/fixed.rc" )
}
edit() { kubectl -n $ENV_NS patch configmap settings --type=merge -p "{\"data\":{\"log_level\":\"$1\"}}" >/dev/null && echo "hand edit: log_level=$1"; }

step_5() {
echo '## step 5: a hand edit'
echo 'prediction: a refresh-only plan exits 2; with ignore_changes a normal plan says nothing and code changes to that field stop arriving.'
fresh
echo '## step 5a: the scheduled check on an environment nobody has touched since its apply'
run <<'CMD'
drift
terraform show -json "$work/drift.tfplan" | jq -r '.resource_drift[] | select(.type == "kubernetes_config_map_v1") | .change |
  "binary_data: \(.before.binary_data | tojson) -> \(.after.binary_data | tojson)", "labels: \(.before.metadata[0].labels | tojson) -> \(.after.metadata[0].labels | tojson)"'
CMD
check "an untouched environment is reported as changed" test "$(changed)" = 3
run <<'CMD'
drift_fixed
CMD
echo '## step 5a2: record what the refresh reads, once, and ask again'
run <<'CMD'
as apply-dev terraform apply -no-color -refresh-only -auto-approve | grep -E '^Apply complete|^Error'; drift
CMD
check "nothing is listed as changed any more" test "$(changed)" = 0
run <<'CMD'
drift_fixed
CMD
check "with the fix, an unchanged environment exits 0" test "$(cat "$work/fixed.rc")" = 0
echo '## step 5a3: after a hand edit'
run <<'CMD'
edit debug; drift
CMD
check "the hand edit is listed" test "$(changed)" = 1
run <<'CMD'
drift_fixed
CMD
check "with the fix, a hand edit still exits 2" test "$(cat "$work/fixed.rc")" = 2
echo '## step 5b: revert: a normal apply puts the code back on the cluster'
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve | grep -E 'log_level|^Plan:|^Apply complete'; live; drift
CMD
check "the revert leaves nothing listed" test "$(changed)" = 0
echo '## step 5c: adopt: change the code to match, then record it in the state'
run <<'CMD'
edit debug
CMD
set_level debug
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
drift
CMD
run <<'CMD'
as apply-dev terraform apply -no-color -refresh-only -auto-approve | grep -E '^Apply complete|^Error'; drift
CMD
echo '## step 5d: ignore_changes on the same field'
add_after "$MODULE" '^resource "kubernetes_config_map_v1" "settings"' '  lifecycle {\n    ignore_changes = [data]\n  }\n' 
run <<'CMD'
grep -A4 '"kubernetes_config_map_v1" "settings"' "$MODULE"
CMD
run <<'CMD'
edit trace
as plan-dev terraform plan -no-color -lock=false -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
drift
CMD
check "a normal plan is silent and the refresh-only plan lists the edit" test "$(changed)" = 1
set_level warn
echo '## step 5e: a pull request that changes the ignored field'
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve | grep -E '^No changes|^Plan:|^Apply complete'; live
drift
CMD
check "the merged change never reached the cluster" test "$(live)" = "log_level=trace page_size=20"
check "after that apply the scheduled check no longer lists the edit" test "$(changed)" = 0
}

# ---------------------------------------------------------------------------
state_meta() { jq -c '{serial, lineage: .lineage[0:8], resources: (.resources | length)}' "$1"; }
pull() { as apply-dev terraform state pull >"$1"; }

step_6() {
echo '## step 6: lost state'
echo 'prediction: a plain apply cannot adopt what exists; a push of the export needs the lineage to match; import blocks work without one; no object is recreated.'
fresh
before=$(uids)
echo '## step 6a: an exported copy, then the state Secret is deleted'
run <<'CMD'
pull "$work/export.tfstate"; state_meta "$work/export.tfstate"
CMD
run <<'CMD'
kubectl -n p10-13-state-dev delete secret tfstate-default-bookstore
CMD
echo '## step 6a2: deliberate: the plan identity, when there is no state yet'
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false 2>&1 | tee "$work/nostate.log" | grep -A3 -E '^Error' | grep -v '^ *$' | cut -c1-200
CMD
check "with no state, the plan identity is refused at the lock" bash -c "tr '\n' ' ' <'$work/nostate.log' | grep -q 'leases.coordination.k8s.io.*forbidden'"
# Merged since the export: one more object, which no old copy knows about.
cat >flags.tf <<'HCL'
resource "kubernetes_config_map_v1" "flags" {
  metadata {
    name      = "flags"
    namespace = "p10-13-dev"
  }
  data = {
    new_checkout = "false"
  }
}
HCL
echo '## step 6b: deliberate: what a plain apply does with no state'
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve 2>&1 | tee "$work/blind.log" | grep -E '^Plan:|^Error|^Apply complete' | cut -c1-160
pull "$work/blind.tfstate"; state_meta "$work/blind.tfstate"
CMD
check "the existing names were refused" said "$work/blind.log" 'already exists'
echo '## step 6c: deliberate: push the export over what that apply left'
run <<'CMD'
as apply-dev terraform state push "$work/export.tfstate" 2>&1 | tee "$work/push.log" | grep -E 'lineage|serial|Failed'
CMD
check "the push is refused for its lineage" said "$work/push.log" 'lineage'
echo '## step 6d: force it, knowing it drops the flags object from the state, then import that one'
cat >imports.tf <<'HCL'
import {
  to = kubernetes_config_map_v1.flags
  id = "p10-13-dev/flags"
}
HCL
run <<'CMD'
as apply-dev terraform state push -force "$work/export.tfstate" && echo pushed
as apply-dev terraform apply -no-color -auto-approve | grep -E 'will be|^Plan:|^Apply complete|^Error'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
CMD
rm imports.tf
check "no object was recreated" test "$(uids)" = "$before"
echo '## step 6e: deliberate: an export that is older than the state is refused'
run <<'CMD'
pull "$work/older.tfstate"
CMD
set_level warn
run <<'CMD'
as apply-dev terraform apply -no-color -auto-approve | grep -E '^Apply complete|^Error'
as apply-dev terraform state push "$work/older.tfstate" 2>&1 | tee "$work/older.log" | grep -E 'lineage|serial|Failed'
CMD
check "the older export is refused for its serial" said "$work/older.log" 'serial'
echo '## step 6f: no export at all: one import block for each object'
flags_uid=$(kubectl -n $ENV_NS get cm flags -o jsonpath='{.metadata.uid}')
run <<'CMD'
kubectl -n p10-13-state-dev delete secret tfstate-default-bookstore
CMD
cat >imports.tf <<'HCL'
import {
  to = module.app.kubernetes_config_map_v1.settings
  id = "p10-13-dev/settings"
}
import {
  to = module.app.kubernetes_secret_v1.db
  id = "p10-13-dev/db"
}
import {
  to = module.app.kubernetes_persistent_volume_claim_v1.orders
  id = "p10-13-dev/orders"
}
import {
  to = kubernetes_config_map_v1.flags
  id = "p10-13-dev/flags"
}
HCL
run <<'CMD'
as apply-dev terraform plan -no-color -out="$work/recover.tfplan" | grep -E 'will be|^ +[~+-] [a-z_]+ +=|^Plan:|^Error'
as apply-dev terraform apply -no-color "$work/recover.tfplan" | grep -E '^Apply complete|^Error'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
pull "$work/imported.tfstate"; state_meta "$work/imported.tfstate"
CMD
rm imports.tf
check "no object was recreated" test "$(uids)" = "$before"
check "flags kept its UID too" test "$(kubectl -n $ENV_NS get cm flags -o jsonpath='{.metadata.uid}')" = "$flags_uid"
}

# ---------------------------------------------------------------------------
# destroys PLANFILE: the volumes a saved plan would delete or replace.
destroys() {
  terraform show -json "$1" | jq -r '.resource_changes[]
    | select(.type | startswith("kubernetes_persistent_volume"))
    | select(.change.actions | index("delete"))
    | "\(.address) actions=\(.change.actions | join(","))"'
}
step_7() {
echo '## step 7: a plan that destroys a volume'
echo 'prediction: a check on the plan JSON refuses it; prevent_destroy refuses it too, until the block itself is removed.'
fresh
echo '## step 7a: give the claim a volume: a Job writes one made-up order to it'
cat >"$work/writer.yaml" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: write-order
  namespace: p10-13-dev
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: writer
          # busybox 1.37.0
          image: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
          command: ["sh", "-c", "echo order-1001 > /data/orders && cat /data/orders"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: orders
YAML
run <<'CMD'
kubectl apply -f "$work/writer.yaml"
kubectl -n p10-13-dev wait --for=condition=complete job/write-order --timeout=180s
kubectl -n p10-13-dev logs job/write-order
kubectl get pv -o custom-columns=CLAIM:.spec.claimRef.name,STATUS:.status.phase,RECLAIM:.spec.persistentVolumeReclaimPolicy | grep -E 'CLAIM|orders'
CMD
# The finished Job would otherwise keep nothing but a Pod object around.
kubectl -n $ENV_NS delete job write-order --wait=true >/dev/null 2>&1
echo '## step 7b: a pull request names a storage class on the claim; the check reads the plan'
add_after "$MODULE" '^    access_modes' '    storage_class_name = "fast"' 
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false -out=replace.tfplan | grep -E 'must be|forces replacement|^Plan:'
destroys replace.tfplan
CMD
check "the check finds the replaced claim" test -n "$(destroys replace.tfplan)"
echo '## step 7c: deliberate: the same change with prevent_destroy on the claim'
add_after "$MODULE" '^resource "kubernetes_persistent_volume_claim_v1"' '  lifecycle {\n    prevent_destroy = true\n  }\n' 
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false 2>&1 | tee "$work/prevent.log" | grep -E '^Error|cannot be destroyed|prevent_destroy' | head -3
CMD
check "prevent_destroy stops the plan" said "$work/prevent.log" 'cannot be destroyed'
echo '## step 7d: the case it does not cover: a pull request removes the whole block'
drop_claim
run <<'CMD'
as plan-dev terraform plan -no-color -lock=false -out=remove.tfplan | grep -E 'will be|because|^Plan:|^Error'
destroys remove.tfplan
CMD
check "the check still finds it" test -n "$(destroys remove.tfplan)"
echo '## step 7e: deliberate: apply that plan without the check, to see what was at stake'
run <<'CMD'
as apply-dev terraform apply -no-color remove.tfplan | grep -E 'Destr|^Apply complete|^Error'
for i in $(seq 1 30); do kubectl get pv -o jsonpath='{.items[*].spec.claimRef.name}' | grep -qw orders || break; sleep 2; done
kubectl get pv -o jsonpath='{.items[*].spec.claimRef.name}' | grep -qw orders && echo 'volume: still there' || echo 'volume: deleted'
CMD
}

# ---------------------------------------------------------------------------
# hits FILE MEMBER VALUE: matching lines of VALUE in one member of a plan zip.
hits() { unzip -p "$1" "$2" 2>/dev/null | grep -a -c -F -- "$3"; true; }

step_8() {
echo '## step 8: what a saved plan file holds'
echo 'prediction: a plan that only changes a ConfigMap still carries the Secret value and, if the backend was given one, the CI token.'
fresh
set_level warn
run <<'CMD'
plan_job cm.tfplan
terraform show -json cm.tfplan | jq -r '.resource_changes[] | select(.change.actions != ["no-op"]) | "\(.address) \(.change.actions | join(","))"'
unzip -Z1 cm.tfplan
CMD
run <<'CMD'
for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits cm.tfplan $m "$TF_VAR_db_password") line(s) with the password"; done
CMD
check "the unrelated plan carries the secret value" test "$(hits cm.tfplan tfstate "$TF_VAR_db_password")" -ge 1
echo '## step 8b: the CI token given to the backend with -backend-config is saved too'
token=$(kubectl create token plan-dev -n p10-13-ci --duration=10m)
( umask 077; printf 'token = "%s"\n' "$token" >"$work/creds.tfbackend" )
rm -rf "$work/tokenjob" && cp -R "$work/repo" "$work/tokenjob" && rm -rf "$work/tokenjob/envs/dev/.terraform"
cd "$work/tokenjob/envs/dev" || die "cd"
run <<'CMD'
as plan-dev terraform init -no-color -lockfile=readonly -backend-config="$work/creds.tfbackend" | grep -E 'successfully'
plan_job token.tfplan
echo "tfplan in the plan file: $(hits token.tfplan tfplan "$token") line(s) with the token"
echo ".terraform/terraform.tfstate: $(grep -c -F "$token" .terraform/terraform.tfstate) line(s) with the token"
CMD
check "the token is in the saved plan" test "$(hits token.tfplan tfplan "$token")" -ge 1
cd "$ROOT" || die "cd"
rm -rf "$work/tokenjob" "$work/creds.tfbackend"
echo '## step 8c: the same Secret as a write-only argument fed by an ephemeral variable'
for f in "$MODULE" main.tf; do
  sed 's/^  sensitive = true$/&\n  ephemeral = true/' "$f" >"$f.new" && mv "$f.new" "$f"
done
awk '/"kubernetes_secret_v1" "db"/ {in_db=1} in_db && /^  data = \{$/ {print "  data_wo_revision = 1"; print "  data_wo = {"; in_db=0; next} {print}' \
  "$MODULE" >"$MODULE.new" && mv "$MODULE.new" "$MODULE"
run <<'CMD'
grep -A10 '"kubernetes_secret_v1" "db"' "$MODULE"
CMD
run <<'CMD'
plan_job wo.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits wo.tfplan $m "$TF_VAR_db_password")"; done
CMD
echo '## step 8d: deliberate: the apply job without the value, then with it'
run <<'CMD'
(unset TF_VAR_db_password; as apply-dev terraform apply -no-color wo.tfplan 2>&1 | grep -A3 -E '^Error|^Apply complete' | grep -v '^ *$')
CMD
run <<'CMD'
as apply-dev terraform apply -no-color wo.tfplan 2>&1 | grep -E '^Error|^Apply complete'
CMD
set_level debug
echo '## step 8e: the next pull request, after the switch to write-only'
run <<'CMD'
secret_in_state
plan_job after.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits after.tfplan $m "$TF_VAR_db_password")"; done
CMD
check "the value is still in the next plan file" test "$(hits after.tfplan tfstate "$TF_VAR_db_password")" -ge 1
echo '## step 8f: replace the Secret object once'
run <<'CMD'
kubectl -n p10-13-dev get secret db -o jsonpath='uid before: {.metadata.uid}{"\n"}'
as apply-dev terraform apply -no-color -auto-approve -replace=module.app.kubernetes_secret_v1.db | grep -E '^Apply complete|^Error'
kubectl -n p10-13-dev get secret db -o jsonpath='uid after:  {.metadata.uid}{"\n"}'
secret_in_state
plan_job clean.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits clean.tfplan $m "$TF_VAR_db_password")"; done
CMD
check "after the replacement the plan file does not carry the value" test "$(hits clean.tfplan tfplan "$TF_VAR_db_password")$(hits clean.tfplan tfstate "$TF_VAR_db_password")$(hits clean.tfplan tfstate-prev "$TF_VAR_db_password")" = 000
echo '## step 8g: and what an import does to it, as in step 6f'
cat >imports.tf <<'HCL'
import {
  to = module.app.kubernetes_secret_v1.db
  id = "p10-13-dev/db"
}
HCL
run <<'CMD'
as apply-dev terraform state rm module.app.kubernetes_secret_v1.db | tail -1
as apply-dev terraform apply -no-color -auto-approve | grep -E '^Apply complete|^Error'
secret_in_state
CMD
rm imports.tf
check "an import puts the value back into the state" test "$(secret_in_state)" = 'keys of data in state: ["password"]'
}

# The names (never the values) of the data keys the state holds for the Secret.
secret_in_state() {
  as apply-dev terraform state pull | jq -r '.resources[] | select(.type == "kubernetes_secret_v1") |
    "keys of data in state: \(.instances[0].attributes.data // {} | keys | tojson)"'
}

# ---------------------------------------------------------------------------
step_9() {
echo '## step 9: rebuild it: the apply wrapper, as shipped and with the sealed answer'
fresh
base64 -d <"$SRC/rebuild/answer/apply.sh.b64" >"$work/answer.sh" || die "the sealed answer"
chmod +x "$work/answer.sh"
run <<'CMD'
"$SRC/rebuild/check.sh"; echo "exit=$?"
CMD
run <<'CMD'
"$SRC/rebuild/check.sh" "$work/answer.sh"; echo "exit=$?"
CMD
check "the sealed answer passes the checks" "$SRC/rebuild/check.sh" "$work/answer.sh"
echo '## step 9b: deliberate: the answer against real Terraform: an approved plan that drops the claim'
drop_claim
run <<'CMD'
plan_job drop.tfplan; as apply-dev "$work/answer.sh" drop.tfplan "$(sha256_of drop.tfplan)"; echo "exit=$?"
kubectl -n p10-13-dev get pvc orders -o name
CMD
check "the claim is still there" kubectl -n $ENV_NS get pvc orders -o name
}

for s in ${LAB_ONLY:-1 2 3 4 5 6 7 8 9}; do "step_$s"; done

echo '## step 10: footprint, then cleanup'
run <<'CMD'
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}}' | grep -E 'control-plane|worker'
cat /proc/pressure/memory
du -sh "$work" | cut -f1
CMD
cd "$work" || exit 1
run <<'CMD'
kubectl delete ns p10-13-dev p10-13-prod p10-13-state-dev p10-13-state-prod p10-13-ci --wait=true --timeout=180s
kubectl get ns --no-headers | grep -c p10-13
CMD
echo "checks failed: $fails"
[ "$fails" = 0 ]
