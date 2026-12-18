#!/usr/bin/env bash
# Chapter 10.02, Terraform at scale: state split by blast radius, module
# versions, plan time and refresh cost. No cluster and no cloud account.
#
# What it shows. One estate of 90 stand-in services (3 environments, 30 each)
# built two ways with local state: as one root, and as a shared root plus one
# root per environment that reads the shared outputs with terraform_remote_state.
# It counts what a no-change plan reads and times it (3 runs each, also with
# -refresh=false and -parallelism=30), then holds a state lock in one root and
# plans in another (the first plan fails on purpose: deliberate). It versions the
# service module with git tags, promotes dev to v1.1.0 while staging and prod stay
# on v1.0.0, and shows what a floating ref does to a fresh checkout (deliberate).
# The last step reads the peak memory of a plan, the disk used and the pressure.
#
# What it creates. One temporary directory: a git repository with the module,
# its Terraform roots with local state, files written under each root and a
# provider cache. No Kubernetes object, no Docker command, no cloud account. Only
# steps 2a and 2c use the network: the Terraform release and its checksum file
# from releases.hashicorp.com (2a) and two providers from registry.terraform.io
# (the first init, 2c). The directory is deleted at the end.
#
# The stand-ins. data.external runs "sleep" for 0.5 s in each service, a model of
# one provider API read: read the timings as ratios, not as any cloud's latency.
# Each service is also one terraform_data and one local_file.
#
# Tools. Terraform is downloaded at the release the chapter pins and checked
# against the SHA-256 published beside it. Providers are pinned to exact versions.
# git, curl, unzip, jq and python3 come from the machine. The version check call
# is off, and the providers are cached once for all roots.
set +e

# Read a command from stdin, print it exactly as it runs, then run it. The
# output is kept in $work/last for expect().
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1 | sed "s#$work#<work>#g" | tee "$work/last"; echo; }
FAILS=0
expect() { if grep -qE -- "$2" "$work/last"; then echo "check: $1: ok"; else echo "check: $1: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
# bench CMD...: run CMD three times and print the wall time of each run.
bench() { local i; TIMEFORMAT='real %3Rs'; for i in 1 2 3; do { time "$@" >/dev/null 2>&1; } 2>&1; done; }
# refreshed: how many objects a no-change plan in the current directory read.
refreshed() { terraform plan "$@" 2>&1 | grep -cE 'Refreshing state|Read complete'; }

TF_V=1.14.8 EXTERNAL_V=2.4.2 LOCAL_V=2.9.1
command -v git >/dev/null && command -v unzip >/dev/null && command -v jq >/dev/null && command -v python3 >/dev/null || { echo "git, unzip, jq and python3 are needed" >&2; exit 2; }
work=$(mktemp -d) && cd "$work" || exit 1
trap 'cd / && rm -rf "$work"' EXIT
mkdir bin cache split
export PATH="$work/bin:$PATH" CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1 TF_PLUGIN_CACHE_DIR="$work/cache"
export TF_CLI_ARGS_init="-no-color" TF_CLI_ARGS_plan="-no-color -input=false" TF_CLI_ARGS_apply="-no-color -input=false"
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@localhost GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@localhost

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
# The SHA-256 of terraform_1.14.8_<os>_<arch>.zip, copied from the file HashiCorp
# publishes beside the release. The script also compares the download with that
# published file, so a changed pin and a changed release both stop the run.
case "$os-$arch" in
  linux-amd64)  TF_SHA=56a5d12f47cbc1c6bedb8f5426ae7d5df984d1929572c24b56f4c82e9f9bf709 ;;
  linux-arm64)  TF_SHA=c953171cde6b25ca0448c3b29a90d2f46c0310121e18742ec8f89631768e770c ;;
  darwin-arm64) TF_SHA=5593670a2d42323847bfb216db17c73a44df201a62f7587928bae16adeabba23 ;;
  darwin-amd64) TF_SHA=26dd7593d22e9d99ec09380f0869718f649be7b7f954d888611335e6a84961f8 ;;
  *) echo "unsupported platform $os-$arch" >&2; exit 2 ;;
esac
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

echo '## step 2a: Terraform at the pinned release, checked against the published SHA-256'
ZIP=terraform_${TF_V}_${os}_${arch}.zip BASE=https://releases.hashicorp.com/terraform/$TF_V
curl -fsSL -o "$ZIP" "$BASE/$ZIP" || { echo "download failed"; exit 2; }
pub=$(curl -fsSL "$BASE/terraform_${TF_V}_SHA256SUMS" | awk -v f="$ZIP" '$2 == f {print $1}')
if [ "$(sha256_of "$ZIP")" = "$TF_SHA" ] && [ "$pub" = "$TF_SHA" ]; then echo "terraform $TF_V: sha256 ${TF_SHA:0:16}... matches the pin and the published file"; else echo "terraform $TF_V: CHECKSUM MISMATCH"; exit 2; fi
unzip -q -o "$ZIP" terraform -d bin && echo
run <<'CMD'
terraform version; git --version | cut -d' ' -f1-3
CMD

# The files every root shares: exact pins, two variables and a gate resource that
# sleeps for 8 s when the variable changes, so step 2f has an apply that holds a lock.
cat >common.tf <<'HCL'
terraform {
  required_version = "1.14.8"
  required_providers {
    external = { source = "hashicorp/external", version = "2.4.2" }
    local    = { source = "hashicorp/local", version = "2.9.1" }
  }
}

variable "latency" {
  type    = number
  default = 0.5
}

variable "gate" {
  type    = string
  default = "0" # any other value makes the apply sleep for 8 seconds
}

resource "terraform_data" "gate" {
  triggers_replace = var.gate
  provisioner "local-exec" {
    command = var.gate == "0" ? "true" : "sleep 8"
  }
}
HCL

echo '## step 2b: the service module in its own git repository, tagged v1.0.0'
mkdir -p registry/service
cat >registry/service/main.tf <<'HCL'
terraform {
  required_providers {
    external = { source = "hashicorp/external", version = ">= 2.4.2" }
    local    = { source = "hashicorp/local", version = ">= 2.9.1" }
  }
}

variable "name" { type = string }
variable "env" { type = string }
variable "latency" { type = number }
variable "out_dir" { type = string }

# One provider read per plan; the sleep stands in for a cloud API round trip.
data "external" "read" {
  program = ["sh", "-c", "cat >/dev/null; sleep ${var.latency}; printf '{\"id\":\"%s\"}' \"$0\"", var.name]
}

resource "terraform_data" "service" {
  input = { name = var.name, env = var.env, backend = data.external.read.result.id }
}

resource "local_file" "rendered" {
  filename             = "${var.out_dir}/${var.env}-${var.name}.json"
  file_permission      = "0640"
  directory_permission = "0750"
  content              = jsonencode({ name = var.name, env = var.env, replicas = 2 })
}
HCL
run <<'CMD'
cd registry/service && git init -q -b main && git add . && git commit -q -m "service module 1.0.0" && git tag v1.0.0
git tag -l; git log --format=%s
CMD

# The roots. @WORK@ and @REF@ are filled in with sed, so the HCL needs no escaping.
mkroot() { # DIR BODYFILE REF ENV
  mkdir -p "$1" && cp common.tf "$1/common.tf" && sed -e "s#@WORK@#$work#" -e "s#@REF@#$3#" -e "s#@ENV@#$4#" "$2" >"$1/main.tf"
}
cat >mono.tpl <<'HCL'
locals {
  services = [for i in range(1, 31) : format("svc%02d", i)]
  instances = { for p in setproduct(["dev", "staging", "prod"], local.services) :
  "${p[0]}-${p[1]}" => { env = p[0], svc = p[1] } }
}

module "service" {
  source   = "git::file://@WORK@/registry/service?ref=@REF@"
  for_each = local.instances
  name     = "bookstore-${each.value.svc}"
  env      = each.value.env
  latency  = var.latency
  out_dir  = "${path.root}/out"
}
HCL
cat >shared.tpl <<'HCL'
resource "terraform_data" "org" { input = "bookstore" }
output "org" { value = terraform_data.org.output }
HCL
cat >env.tpl <<'HCL'
data "terraform_remote_state" "shared" {
  backend = "local"
  config  = { path = "../shared/terraform.tfstate" }
}

module "service" {
  source   = "git::file://@WORK@/registry/service?ref=@REF@"
  for_each = toset([for i in range(1, 31) : format("svc%02d", i)])
  name     = "${data.terraform_remote_state.shared.outputs.org}-${each.key}"
  env      = "@ENV@"
  latency  = var.latency
  out_dir  = "${path.root}/out"
}
HCL

echo '## step 2c: one root for the whole estate: 90 services, one local state'
mkroot mono mono.tpl v1.0.0 x
run <<'CMD'
cd mono && terraform init | grep -E 'Initializing|Installing|Terraform has been'
terraform apply -auto-approve | grep '^Apply complete'
terraform state list | wc -l | sed 's/^ *//; s/$/ objects in one state/'
echo "state file: $(wc -c < terraform.tfstate | tr -d ' ') bytes"
CMD
expect "the monolith applied" 'Apply complete'

echo '## step 2d: what a plan with nothing to change costs in that root'
run <<'CMD'
cd mono
echo "objects read per plan: $(refreshed)"
bench terraform plan
CMD
run <<'CMD'
cd mono
echo "objects read with -refresh=false (managed resources are skipped, data sources are not): $(refreshed -refresh=false)"
bench terraform plan -refresh=false
echo "with -parallelism=30 (default 10):"
bench terraform plan -parallelism=30
CMD

echo '## step 2e: the same estate split by blast radius: shared, dev, staging, prod, each with its own state'
mkroot split/shared shared.tpl x x
for e in dev staging prod; do mkroot split/$e env.tpl v1.0.0 $e; done
run <<'CMD'
for d in shared dev staging prod; do
  echo "== $d"; (cd split/$d && terraform init | grep -E 'Installing|has been' | sed 's/^- //' && terraform apply -auto-approve | grep '^Apply complete')
done
CMD
run <<'CMD'
cd split/dev
echo "objects read per plan in dev: $(refreshed)"
bench terraform plan
terraform plan | grep -E '^(Plan:|No changes)'
CMD
expect "dev has nothing to change" 'No changes'
run <<'CMD'
cd split
echo "the shared state exposes: $(jq -c '.outputs | keys' shared/terraform.tfstate); the file holds $(jq '.resources | length' shared/terraform.tfstate) resource(s) and every field of them"
for d in dev staging prod; do echo "$d: $(jq '.resources | length' $d/terraform.tfstate) state entries"; done
CMD

echo '## step 2f: one state lock: an apply holds it, a plan in the same root fails (deliberate), a plan in another root does not'
run <<'CMD'
cd mono && (terraform apply -auto-approve -var gate=1 >/dev/null 2>&1 &)
sleep 4
echo "--- plan in the same root while that apply runs (deliberate: expected to fail)"
terraform plan -var gate=1 2>&1 | grep -E 'Error acquiring|Path:|Operation:|Version:'
echo "--- wait for the lock, then plan"
terraform plan -var gate=1 -lock-timeout=60s | grep -E '^(Plan:|No changes)'
CMD
expect "the second plan was refused" 'Error acquiring the state lock'
run <<'CMD'
(cd split/dev && terraform apply -auto-approve -var gate=1 >/dev/null 2>&1 &)
sleep 4
echo "--- apply running in dev; plan in prod:"
cd split/prod && terraform plan | grep -E '^(Plan:|No changes)'
echo "--- wait for dev, then put its gate back (one replaced object):"
cd ../dev && terraform apply -auto-approve -lock-timeout=60s | grep '^Apply complete'
CMD
expect "prod planned while dev held its lock" 'No changes'

echo '## step 2g: module versions: dev moves to v1.1.0, staging and prod stay on v1.0.0'
run <<'CMD'
cd registry/service
sed -i.bak 's/replicas = 2 })/replicas = 2, labels = { owner = "platform" } })/' main.tf && rm main.tf.bak
git commit -q -am "service module 1.1.0: owner label" && git tag v1.1.0
git tag -l
CMD
echo '--- in the one-root estate the same bump reaches every environment at once (a copy of that root)'
run <<'CMD'
cp -R mono mono-bump && cd mono-bump && sed -i.bak 's/ref=v1.0.0/ref=v1.1.0/' main.tf && rm main.tf.bak
terraform init | grep -E 'Downloading'
terraform plan -var gate=1 | grep -E '^(Plan:|No changes)'
cd .. && rm -rf mono-bump
CMD
expect "one root, one ref, three environments" '^Plan: 90 to add, 0 to change, 90 to destroy'
echo '--- in the split estate, dev moves first'
run <<'CMD'
cd split
sed -i.bak 's/ref=v1.0.0/ref=v1.1.0/' dev/main.tf && rm dev/main.tf.bak
(cd dev && terraform init | grep -E 'Downloading|has been')
for e in dev staging prod; do echo "$e: $(jq -r '.Modules[] | select(.Key != "") | .Source' $e/.terraform/modules/modules.json | sed 's#.*registry/service##' | sort -u | tr '\n' ' ')"; done
CMD
run <<'CMD'
cd split
for e in dev staging prod; do echo "$e: $(cd $e && terraform plan | grep -E '^(Plan:|No changes)')"; done
CMD
expect "only dev has changes" '^dev: Plan: 30 to add, 0 to change, 30 to destroy'
expect "staging and prod are untouched" '^prod: No changes'
echo '--- deliberate: a copy of prod whose ref floats on the branch (state and files copied, .terraform removed)'
run <<'CMD'
cd split && mkdir floating && cp -R prod/. floating/ && rm -rf floating/.terraform
sed -i.bak 's/ref=v1.0.0/ref=main/' floating/main.tf && rm floating/main.tf.bak
cd floating && terraform init | grep -E 'Downloading|has been'
terraform plan | grep -E '^(Plan:|No changes)'
CMD
expect "a floating ref changed what prod would apply" '^Plan: 30 to add'

echo '## step 2h: footprint'
run <<'CMD'
cd mono
python3 -I -c 'import resource, subprocess, sys; subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); r = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss; print("peak memory of the %d-service plan: %d MiB" % (90, r / (1048576 if sys.platform == "darwin" else 1024)))' terraform plan
echo "disk: $(du -sk .. | cut -f1) KiB in all, of which $(du -sk ../cache | cut -f1) KiB is the provider cache"
echo "containers: none (no Docker, no cluster)"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "/proc/pressure/memory: not available on this system"; fi
CMD

[ -n "${LAB_SUMMARY:-}" ] && echo "10-02-scale: $FAILS failed check(s)" >> "$LAB_SUMMARY"
echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
