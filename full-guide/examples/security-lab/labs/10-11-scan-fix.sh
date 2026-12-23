#!/usr/bin/env bash
# Chapter 10.11, after step 7: the fix for four of the Trivy findings on the
# guide's GKE Terraform root, examples/gke/terraform. No cluster is used.
#
# What it shows. The scan of the root as it was when steps 6 and 7 were
# recorded (read from git history), the change, the same scan on the root as it
# is now, the two findings that come back with enable_flow_logs = false
# (deliberate), and the root's "terraform test" suite on the new root.
#
# What it creates. A work directory under the system temporary directory, which
# holds pinned copies of Terraform and Trivy, copies of the two roots and the
# Trivy cache. It is removed on exit. Nothing else is written.
#
# Nothing reaches a cloud: Trivy reads files, and "terraform test" runs against
# a mock "google" provider, with no plan or apply against a project. The only
# outbound calls are the downloads of the two tools and the provider and, on a
# shallow checkout, a blobless clone of this repository.
#
# Trivy runs with --skip-check-update, so it uses the checks embedded in its
# binary. Both tools are checked against the SHA-256 their release publishes,
# and the provider against the hashes in the root's .terraform.lock.hcl.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
# The output of the latest command is kept in $LAST, for the checks that follow it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >"$LAST" 2>&1; cat "$LAST"; echo; }

SUMMARY=${LAB_SUMMARY:-/dev/null}
fails=0
# check DESCRIPTION COMMAND...: record one result line, count a failure.
check() {
  local desc=$1; shift
  if "$@"; then echo "check ok: $desc"; echo "ok: $desc" >>"$SUMMARY"
  else echo "CHECK FAILED: $desc"; echo "FAILED: $desc" >>"$SUMMARY"; fails=$((fails + 1)); fi
  echo
}

TF_V=1.17.3 TRIVY_V=0.76.1
# The last commit that holds the root as steps 2 to 7 were recorded on it.
GKE_COMMIT=9fd08a7559607c80f0b4c6b6a3464e1265bfc5de

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
NEW="$REPO/full-guide/examples/gke/terraform"
[ -f "$NEW/main.tf" ] && [ -f "$NEW/tests/gke.tftest.hcl" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in curl jq unzip tar git diff; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

work=$(mktemp -d) && cd "$work" || exit 1
trap 'cd / && rm -rf "$work"' EXIT
LAST="$work/last.txt"; : >"$LAST"
mkdir bin dl tmp
export TF_IN_AUTOMATION=1 TF_INPUT=0 TRIVY_CACHE_DIR="$work/trivy-cache" TRIVY_DISABLE_TELEMETRY=true
export PATH="$work/bin:$PATH"

HIST=$REPO
if ! git -C "$REPO" cat-file -e "$GKE_COMMIT^{commit}" 2>/dev/null; then
  HIST=$work/history
  git clone -q --filter=blob:none --no-checkout \
    https://github.com/abd-ulbasit/bookstore-kubernetes-guide.git "$HIST" >/dev/null 2>&1 \
    || { echo "no git history here and the clone of the public repository failed" >&2; exit 2; }
fi
mkdir history-root
git -C "$HIST" archive "$GKE_COMMIT" full-guide/examples/gke/terraform | tar -x -C history-root
OLD=$work/history-root/full-guide/examples/gke/terraform
[ -f "$OLD/main.tf" ] || { echo "could not read the GKE root at $GKE_COMMIT" >&2; exit 2; }

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)
    TF_PLAT=linux_amd64 TF_SHA=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
    TV_PLAT=Linux-64bit TV_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  linux-arm64)
    TF_PLAT=linux_arm64 TF_SHA=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db
    TV_PLAT=Linux-ARM64 TV_SHA=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f ;;
  darwin-arm64)
    TF_PLAT=darwin_arm64 TF_SHA=1ec818694f4905a016f34daf131ea6e8a058d1c8fb031eca3b63a19d1f22d184
    TV_PLAT=macOS-ARM64 TV_SHA=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5 ;;
  *) echo "no pinned downloads for $os-$arch" >&2; exit 2 ;;
esac

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# get NAME URL PIN PUBLISHED_URL PUBLISHED_FILENAME DEST: download, then require
# the file to match the pin and the pin to match the checksum the release
# publishes. PUBLISHED_FILENAME picks a line of a multi-file checksum list; empty
# means the first field of the first line. Any failure ends the run, before the
# file is used, and removes it.
get() {
  curl -fsSL --retry 3 -o "$6" "$2" || { echo "$1: download failed"; rm -f "$6"; exit 2; }
  local got pub
  got=$(sha256_of "$6")
  if [ -n "$5" ]; then pub=$(curl -fsSL --retry 3 "$4" | grep -E "[ *]$5\$" | head -1 | cut -d' ' -f1)
  else pub=$(curl -fsSL --retry 3 "$4" | head -1 | cut -d' ' -f1); fi
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then echo "$1: sha256 ${3:0:16}... matches the pin and the published file"
  else echo "$1: CHECKSUM MISMATCH (file ${got:0:16}, pin ${3:0:16}, published ${pub:0:16})"; rm -f "$6"; exit 2; fi
}

echo '## step 7a: the two tools, each at the release step 1 pins, checked the same way'
get "terraform $TF_V" "https://releases.hashicorp.com/terraform/$TF_V/terraform_${TF_V}_$TF_PLAT.zip" "$TF_SHA" "https://releases.hashicorp.com/terraform/$TF_V/terraform_${TF_V}_SHA256SUMS" "terraform_${TF_V}_$TF_PLAT.zip" dl/tf.zip
get "trivy $TRIVY_V" "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_$TV_PLAT.tar.gz" "$TV_SHA" "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_checksums.txt" "trivy_${TRIVY_V}_$TV_PLAT.tar.gz" dl/trivy.tgz
unzip -oq dl/tf.zip terraform -d bin && tar -xzf dl/trivy.tgz -C bin trivy || exit 2
chmod +x bin/*
echo

# One line per finding, as steps 6 and 7 print them. A fresh TMPDIR keeps a
# damaged module cache from dropping findings. A scan that fails prints
# SCAN FAILED, so that it never reads as a scan with no findings.
scan() { # DIR [trivy flags...]
  local d=$1; shift
  (set -o pipefail; cd "$d" && TMPDIR="$work/tmp" trivy config --quiet --skip-check-update "$@" --format json --output "$work/scan.json" . &&
    jq -r '.Results[] | select(.Misconfigurations) | .Misconfigurations[] | "\(.ID) \(.Severity) \(.CauseMetadata.Resource): \(.Title[0:60])"' "$work/scan.json" | sort) || echo 'SCAN FAILED'
}
ids() { grep -oE '^GCP-[0-9]+' "$LAST" | tr '\n' ' ' | sed 's/ $//'; }

mkdir old new
cp -R "$OLD/." old/ && cp -R "$NEW/." new/ && rm -rf old/.terraform new/.terraform

echo '## step 7b: the root as steps 6 and 7 scanned it, read from git history'
run <<'CMD'
git -C "$HIST" log -1 --format='%h %cs' "$GKE_COMMIT"
scan old
CMD
check "the old root has the five findings of step 6" test "$(ids)" = "GCP-0029 GCP-0054 GCP-0059 GCP-0075 GCP-0076"

echo '## step 7c: the change to the two files that declare resources'
run <<'CMD'
diff -U0 old/main.tf new/main.tf | grep -E '^\+' | grep -vE '^(\+\+\+|\+ *#|\+$)'
diff -U0 old/gpu.tf new/gpu.tf | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)'
grep -A14 '^variable "enable_flow_logs"' new/variables.tf | grep -E '^variable|^  type|^  default'
CMD
check "the new root states all three settings" bash -c "grep -q 'private_ip_google_access = true' new/main.tf && grep -q 'flow_sampling        = 0.1' new/main.tf && grep -q 'image_type = \"COS_CONTAINERD\"' new/main.tf"

echo '## step 7d: the same scan on the root as it is now'
run <<'CMD'
scan new
CMD
check "only GCP-0059 (public nodes) is left" test "$(ids)" = "GCP-0059"

printf 'project_id       = "example-project"\nauthorized_cidrs = ["203.0.113.7/32"]\nprivate_nodes    = true\n' >private.tfvars
run <<'CMD'
echo "findings with private_nodes = true: $(scan new --tf-vars ../private.tfvars | wc -l | tr -d ' ')"
CMD
check "no finding with private nodes" grep -qx 'findings with private_nodes = true: 0' "$LAST"

echo '## step 7e (deliberate): flow logs switched off, and the two findings about them return'
printf 'project_id       = "example-project"\nauthorized_cidrs = ["203.0.113.7/32"]\nenable_flow_logs = false\n' >nologs.tfvars
run <<'CMD'
scan new --tf-vars ../nologs.tfvars
CMD
check "GCP-0029 and GCP-0076 return without log_config" test "$(ids)" = "GCP-0029 GCP-0059 GCP-0076"

echo '## step 7f: terraform test on the new root, against the mock provider'
run <<'CMD'
(cd new && terraform init -input=false -no-color -lockfile=readonly 2>&1 | grep -E 'Installed|Terraform has been')
CMD
find new/.terraform/providers -name 'terraform-provider-google_v6.50.0*' 2>/dev/null | grep -q . || { echo "the google provider 6.50.0 is not installed: init refused (a hash differs from the lock file?)" >&2; exit 2; }
run <<'CMD'
(cd new && terraform test -no-color 2>&1); echo "exit=$?"
CMD
check "all eleven runs pass" grep -q 'Success! 11 passed, 0 failed' "$LAST"

echo '## summary'
echo "checks failed: $fails"
[ "$fails" = 0 ]
