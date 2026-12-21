#!/usr/bin/env bash
# Chapter 10.12: AKS for engineers who know EKS. Tier A, cluster none.
#
# The chapter is taught from Microsoft's documentation. This lab covers only the
# part that runs offline: an azurerm Terraform root for an AKS cluster
# (examples/aks/terraform), checked three ways. Nothing here touches Azure: no
# AKS cluster is created, no credential is read, and nothing reaches a cloud. The
# script creates no kind cluster and runs no Pod, so there is no namespace to
# label and no image to pin.
#
#   Part 1  terraform validate on the root, with the azurerm 5.16.0 provider
#           installed from the committed lock file.
#   Part 2  terraform test with a mock azurerm provider: nine plans in memory
#           that assert the secure shape (local accounts off, Entra with Azure
#           RBAC, Workload ID, Azure CNI Overlay with Cilium, private API
#           server, the stable upgrade channel and the node OS channel) and
#           that five bad inputs are refused.
#   Part 3  A deliberate regression in a copy, which the same tests catch, and
#           a deliberate omission in the tests, which shows what a mock cannot
#           invent.
#   Part 4  The address arithmetic behind the overlay and node-subnet checks,
#           from terraform console.
#   Part 5  Trivy 0.76.1 on the root, then on a deliberately weak copy. The
#           root fixes four of the five findings; AZU-0067 (LOW) stays as a
#           known gap.
#
# The tools are downloaded here at pinned releases, each checked against the
# SHA-256 the release publishes; a mismatch stops the script before the file is
# used. The azurerm provider is installed from the lock file, which pins its
# hashes, with -lockfile=readonly. Trivy runs with
# TRIVY_SKIP_CHECK_UPDATE=true, so it uses only the checks built into the pinned
# binary and downloads no check bundle.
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
fail() { echo "stopping: $*" >&2; exit 2; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
ROOT_SRC="$REPO/full-guide/examples/aks/terraform"
[ -f "$ROOT_SRC/main.tf" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin tf-plugin-cache trivy-cache
export PATH="$work/bin:$PATH"
# A cache set before the run is kept, so a second run does not download the
# provider again.
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$work/tf-plugin-cache}" TF_IN_AUTOMATION=1 TF_INPUT=0
export TF_CLI_ARGS_init="-no-color" TF_CLI_ARGS_validate="-no-color" TF_CLI_ARGS_test="-no-color" TF_CLI_ARGS_fmt="-no-color"
export TRIVY_CACHE_DIR="${TRIVY_CACHE_DIR:-$work/trivy-cache}"
# The checks embedded in the pinned binary only: no mutable check bundle download.
export TRIVY_SKIP_CHECK_UPDATE=true
# No Azure credential of any kind is read: clear anything that could be one.
for v in $(env | sed -n 's/^\(ARM_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done
mkdir -p "$TF_PLUGIN_CACHE_DIR" "$TRIVY_CACHE_DIR"
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
echo '## step 0: install Terraform and Trivy at pinned releases, each checked against its published SHA-256'
# ---------------------------------------------------------------------------
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fetch URL SHA256 FILE: download, refuse on a mismatch and delete the file, say
# what was checked.
fetch() {
  curl -fsSL --retry 3 -o "$3" "$1" || { echo "download failed: $1" >&2; rm -f "$3"; return 1; }
  local got; got=$(sha256_of "$3")
  if [ "$got" != "$2" ]; then echo "SHA-256 mismatch for $3: published $2, got $got" >&2; rm -f "$3"; return 1; fi
  echo "verified $3 sha256 $2"
}

TF_V=1.17.3 TRIVY_V=0.76.1
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    tf_plat=linux_amd64;  tf_sha=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
    tv_plat=Linux-64bit;  tv_sha=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  Linux-aarch64|Linux-arm64)
    tf_plat=linux_arm64;  tf_sha=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db
    tv_plat=Linux-ARM64;  tv_sha=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f ;;
  Darwin-arm64)
    tf_plat=darwin_arm64; tf_sha=1ec818694f4905a016f34daf131ea6e8a058d1c8fb031eca3b63a19d1f22d184
    tv_plat=macOS-ARM64;  tv_sha=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5 ;;
  *) echo "no pinned download for $(uname -s)-$(uname -m); the checksums for other platforms are on each release page" >&2; exit 2 ;;
esac
for t in curl tar unzip jq; do command -v "$t" >/dev/null 2>&1 || fail "missing tool: $t"; done
fetch "https://releases.hashicorp.com/terraform/${TF_V}/terraform_${TF_V}_${tf_plat}.zip" "$tf_sha" tf.zip || fail "terraform download"
unzip -oq tf.zip terraform -d bin
fetch "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_V}/trivy_${TRIVY_V}_${tv_plat}.tar.gz" "$tv_sha" trivy.tgz || fail "trivy download"
tar -xzf trivy.tgz -C bin trivy
echo
run <<'CMD'
terraform version | head -1; trivy --version | head -1
CMD

# A working copy of the root: the files git holds, without any .terraform left by an earlier run.
copy_root() { mkdir -p "$1" && (cd "$ROOT_SRC" && tar -cf - --exclude=.terraform .) | (cd "$1" && tar -xf -); }
copy_root root

# ---------------------------------------------------------------------------
echo '## part 1: the root validates against the real azurerm provider schema'
# ---------------------------------------------------------------------------
echo '## step 1: what the root holds'
run <<'CMD'
(cd root && ls -1 *.tf tests/*.tftest.hcl && grep -E 'version|constraints' .terraform.lock.hcl)
CMD

echo '## step 2: init from the lock file (readonly: a changed provider hash is refused), then fmt and validate'
run <<'CMD'
(cd root && terraform init -backend=false -input=false -lockfile=readonly 2>&1 | tee "$work/init.log" | grep -E 'Installing|Installed|Terraform has been successfully')
CMD
grep -q 'Terraform has been successfully initialized' "$work/init.log" || fail "terraform init did not install the locked provider"
run <<'CMD'
(cd root && terraform fmt -check -recursive; echo "fmt exit=$?"; terraform validate)
CMD
check "terraform validate passes on the root" bash -c "cd root && terraform validate >/dev/null 2>&1"

echo '## step 2b (deliberate): a lock file whose hashes do not match the provider is refused'
copy_root badlock
sed -i.bak -e 's#"h1:[^"]*"#"h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="#g' -e 's#"zh:[^"]*"#"zh:0000000000000000000000000000000000000000000000000000000000000000"#g' badlock/.terraform.lock.hcl
run <<'CMD'
(cd badlock && terraform init -backend=false -input=false -lockfile=readonly 2>&1 | grep -E '^Error|checksums previously'; echo "init exit=${PIPESTATUS[0]}")
CMD
check "init refuses a provider that does not match the lock file" bash -c "cd badlock && terraform init -backend=false -input=false -lockfile=readonly 2>&1 | tr '\\n' ' ' | grep -q 'checksums previously recorded'"

# ---------------------------------------------------------------------------
echo '## part 2: terraform test against a mock azurerm provider'
# ---------------------------------------------------------------------------
echo '## step 3: nine plans in memory; five must be refused by a validation block'
run <<'CMD'
(cd root && terraform test 2>&1 | tee "$work/test.log")
CMD
check "terraform test: 9 passed, 0 failed" grep -q 'Success! 9 passed, 0 failed.' "$work/test.log"

echo '## step 4: the secure assertions, read as a list'
run <<'CMD'
(cd root && grep -E '^\s+error_message' tests/aks.tftest.hcl | sed 's/^ *error_message = //' | head -12)
CMD

# ---------------------------------------------------------------------------
echo '## part 3: the tests catch a regression, and a mock has limits'
# ---------------------------------------------------------------------------
echo '## step 5 (deliberate): a copy where someone re-enabled local accounts and dropped the overlay'
copy_root planted
sed -i.bak -e 's/local_account_disabled            = true/local_account_disabled            = false/' \
           -e 's/network_plugin_mode = "overlay"/network_plugin_mode = null/' planted/main.tf
(cd planted && terraform init -backend=false -input=false -lockfile=readonly >/dev/null 2>&1) || fail "init of the planted copy"
run <<'CMD'
diff -u root/main.tf planted/main.tf | grep -E '^[-+] '
CMD
run <<'CMD'
(cd planted && terraform test 2>&1 | tee "$work/planted.log" | grep -E '^  run |^Failure|^local accounts must|^the network plugin must|^tests/')
CMD
check "the planted regression fails terraform test" grep -q 'local accounts must be disabled' "$work/planted.log"
check "the planted regression fails the overlay assertion too" grep -q 'never kubenet' "$work/planted.log"

echo '## step 6 (deliberate): the same tests without the mock_data for the client config'
copy_root nomock
/usr/bin/awk '/mock_data "azurerm_client_config"/{skip=1} skip{ if ($0 ~ /^  }/) {skip=0}; next } {print}' root/tests/aks.tftest.hcl >nomock/tests/aks.tftest.hcl
(cd nomock && terraform init -backend=false -input=false -lockfile=readonly >/dev/null 2>&1) || fail "init of the nomock copy"
run <<'CMD'
(cd nomock && grep -c mock_data tests/aks.tftest.hcl; terraform test 2>&1 | tee "$work/nomock.log" | grep -E '^  run "secure_defaults"|^Error: expected' | head -3)
CMD
check "an unset mock value fails the provider's own UUID validation" grep -q 'to be a valid UUID' "$work/nomock.log"

# ---------------------------------------------------------------------------
echo '## part 4: the address arithmetic behind the overlay checks'
# ---------------------------------------------------------------------------
mkdir -p calc
echo '## step 7: how many nodes a pod CIDR holds when every node takes one /24'
run <<'CMD'
(cd calc && echo '{ for p in [24, 22, 20, 18, 16, 14, 12, 11] : "/${p}" => pow(2, 24 - p) }' | terraform console)
CMD
echo '## step 8: usable addresses in a node subnet (Azure reserves five), and the legacy node-subnet model'
run <<'CMD'
(cd calc && echo '{ for p in [28, 27, 26, 24, 23, 22] : "/${p}" => pow(2, 32 - p) - 5 }' | terraform console)
CMD
run <<'CMD'
(cd calc && echo 'floor((pow(2, 32 - 24) - 5) / (30 + 1))' | terraform console)
CMD
echo '## step 8b: the DNS service address the root derives from the service CIDR'
run <<'CMD'
(cd calc && echo 'cidrhost("10.96.0.0/16", 10)' | terraform console)
CMD

# ---------------------------------------------------------------------------
echo '## part 5: Trivy on the root, on a deliberately weak copy, and the fixes'
# ---------------------------------------------------------------------------
list_findings() { trivy config --quiet --format json --skip-dirs '**/.terraform' "$1" 2>/dev/null | jq -r '.Results[]?.Misconfigurations[]? | "\(.ID) \(.Severity) \(.Title)"' | sort; }
export -f list_findings 2>/dev/null

echo '## step 9: the root, every severity'
run <<'CMD'
list_findings root
CMD
echo '## step 10: the root, the gate the repository runs (HIGH and CRITICAL, exit 1 on a finding)'
run <<'CMD'
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs '**/.terraform' root | grep terraform; echo "exit=${PIPESTATUS[0]}"
CMD
check "trivy reports nothing at HIGH or CRITICAL on the root" bash -c "trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs '**/.terraform' root >/dev/null 2>&1"

echo '## step 11 (deliberate): a weak copy with a public API server, no network policy and no Azure Monitor agent'
copy_root weak
sed -i.bak '/variable "private_cluster_enabled"/,/^}/ s/default     = true/default     = false/' weak/variables.tf
sed -i.bak -e '/network_policy      = "cilium"/d' -e '/^  oms_agent {/,/^  }/d' weak/main.tf
(cd weak && terraform init -backend=false -input=false -lockfile=readonly >/dev/null 2>&1) || fail "init of the weak copy"
run <<'CMD'
diff -u root/main.tf weak/main.tf | grep -E '^[-+] ' ; diff -u root/variables.tf weak/variables.tf | grep -E '^[-+] '
CMD
echo '## step 12: terraform validate cannot see a weak policy choice; Trivy and the tests can'
run <<'CMD'
(cd weak && terraform validate)
CMD
run <<'CMD'
list_findings weak
CMD
run <<'CMD'
(cd weak && terraform test 2>&1 | grep -E '^  run "secure_defaults"|^Error: Invalid value|^A public API server|^private_cluster|^Failure')
CMD
check "terraform validate accepts the weak copy" bash -c "cd weak && terraform validate >/dev/null 2>&1"
check "trivy fails the weak copy at HIGH or CRITICAL" bash -c "! trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs '**/.terraform' weak >/dev/null 2>&1"
check "terraform test fails the weak copy" bash -c "cd weak && ! terraform test >/dev/null 2>&1"

# ---------------------------------------------------------------------------
echo '## step 13: footprint, measured'
# ---------------------------------------------------------------------------
peak() { python3 -I -c 'import resource, subprocess, sys
subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
kib = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
if sys.platform == "darwin": kib //= 1024
print("peak resident set of the largest process: %d MiB" % (kib // 1024))' "$@"; }
export -f peak 2>/dev/null
run <<'CMD'
(cd root && peak terraform test)
CMD
run <<'CMD'
(cd root && peak trivy config --quiet --skip-dirs '**/.terraform' .)
CMD
run <<'CMD'
du -sh "$TF_PLUGIN_CACHE_DIR" | cut -f1
CMD
run <<'CMD'
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this host"
CMD

echo "elapsed: ${SECONDS} seconds"
echo "checks failed: $fails"
[ "$fails" = 0 ]
