#!/usr/bin/env bash
# Chapter 10.07: IaC scanning and cloud IAM guardrails. Tier A (kind).
#
# What it shows, with no cloud account anywhere:
#   Part 1  Trivy 0.76.1 and Checkov 3.4.14 on one deliberately weak Terraform
#           fixture: what each reports, what only one of them reports, what
#           neither reports, an inline skip with a reason, SARIF, and a
#           fail-on-HIGH gate. A scoped iam:PassRole policy as the fix.
#   Part 2  tflint 0.66.0 with the terraform ruleset and the aws ruleset 0.50.0.
#   Part 3  terraform test with a mock provider and command = plan: a module's
#           encryption, boundary and trust-policy rules asserted without
#           creating anything, and a regression the test catches.
#   Part 4  An offline plan of the weak fixture (fake keys, every call to AWS
#           switched off), read with terraform show -json and a jq guardrail
#           that catches what both scanners missed.
#   Part 5  On a kind cluster you own: a secret in state against a write-only
#           value, a moved block, and an import block with generated config,
#           all through the Terraform kubernetes provider.
#
# Parts 1 to 4 need no cluster. Part 5 runs only against a kind cluster you
# own: the kubectl context must start with kind-, and Part 5 is skipped when it
# does not. Part 5 creates two namespaces, p10-07-app and p10-07-clickops,
# labelled restricted, and Secrets in p10-07-app. It runs no Pod. Terraform
# destroys what it created and the script deletes both namespaces. Nothing in
# this lab reaches a cloud: the AWS provider runs with fake static keys and
# every call to AWS switched off, the mock provider runs in memory, and no
# resource is ever applied against AWS.
#
# The tools are downloaded here at pinned releases, each checked against the
# SHA-256 the release publishes. Checkov is a Python package: its wheel is
# checked the same way, and its dependencies then resolve from PyPI unpinned.
# Third-party images: none. The lab starts no workload.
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

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin tf-plugin-cache trivy-cache tflint-plugins
export PATH="$work/bin:$work/ckv/bin:$PATH"
# A cache set before the run is kept, so a second run does not download the
# AWS provider again.
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$work/tf-plugin-cache}" TF_IN_AUTOMATION=1 TF_INPUT=0
export TRIVY_CACHE_DIR="${TRIVY_CACHE_DIR:-$work/trivy-cache}" TFLINT_PLUGIN_DIR="${TFLINT_PLUGIN_DIR:-$work/tflint-plugins}"
export CHECKOV_RUN_SCA_PACKAGE_SCAN_V2=false

have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    [ -d "$work/k8s" ] && (cd "$work/k8s" && terraform destroy -auto-approve -no-color >/dev/null 2>&1)
    kubectl delete ns p10-07-app p10-07-clickops --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# step 0: the tools, at pinned releases, each checked against a published SHA-256
# ---------------------------------------------------------------------------
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fetch URL SHA256 FILE: download, refuse on a mismatch, say what was checked.
fetch() {
  curl -fsSL --retry 3 -o "$3" "$1" || { echo "download failed: $1" >&2; return 1; }
  local got; got=$(sha256_of "$3")
  if [ "$got" != "$2" ]; then echo "SHA-256 mismatch for $3: published $2, got $got" >&2; return 1; fi
  echo "verified $3 sha256 $2"
}

TF_V=1.17.3 TRIVY_V=0.76.1 TFLINT_V=0.66.0 CHECKOV_V=3.4.14
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    tf_plat=linux_amd64;  tf_sha=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
    tl_plat=linux_amd64;  tl_sha=22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e
    tv_plat=Linux-64bit;  tv_sha=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  Linux-aarch64|Linux-arm64)
    tf_plat=linux_arm64;  tf_sha=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db
    tl_plat=linux_arm64;  tl_sha=1105a0a5ddee7cdac7957a3475571a946b839192ea1bc0c722c6c4686001067e
    tv_plat=Linux-ARM64;  tv_sha=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f ;;
  Darwin-arm64)
    tf_plat=darwin_arm64; tf_sha=1ec818694f4905a016f34daf131ea6e8a058d1c8fb031eca3b63a19d1f22d184
    tl_plat=darwin_arm64; tl_sha=859b26af07ead7e65cee7eec9d050b2e2571dc28395b7a39191cae088cd67803
    tv_plat=macOS-ARM64;  tv_sha=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5 ;;
  *) echo "no pinned download for $(uname -s)-$(uname -m); the checksums for other platforms are on each release page" >&2; exit 2 ;;
esac
CKV_URL=https://files.pythonhosted.org/packages/bb/02/bd19e80049706678cca35dd4ce2ed524cdbb0c045cf42cfea1233a40b36d/checkov-3.4.14-py3-none-any.whl
CKV_SHA=8d3f647d24efd27552aed22084067afef080e767be91dc7c4c24d5f77fb021cc

echo '## step 0: install the tools at pinned releases, each checked against its published SHA-256'
fetch "https://releases.hashicorp.com/terraform/${TF_V}/terraform_${TF_V}_${tf_plat}.zip" "$tf_sha" tf.zip || exit 2
unzip -oq tf.zip terraform -d bin
fetch "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_V}/trivy_${TRIVY_V}_${tv_plat}.tar.gz" "$tv_sha" trivy.tgz || exit 2
tar -xzf trivy.tgz -C bin trivy
fetch "https://github.com/terraform-linters/tflint/releases/download/v${TFLINT_V}/tflint_${tl_plat}.zip" "$tl_sha" tflint.zip || exit 2
unzip -oq tflint.zip tflint -d bin
fetch "$CKV_URL" "$CKV_SHA" checkov-${CHECKOV_V}-py3-none-any.whl || exit 2
python3 -m venv ckv && ckv/bin/pip install --quiet --disable-pip-version-check "./checkov-${CHECKOV_V}-py3-none-any.whl" >/dev/null 2>&1
echo
run <<'CMD'
terraform version | head -1; trivy --version | head -1; tflint --version | head -1; checkov --version
CMD

# ---------------------------------------------------------------------------
echo '## part 1: two scanners, one deliberately weak fixture'
# ---------------------------------------------------------------------------
mkdir -p weak
cat >weak/providers.tf <<'HCL'
# Offline plans: fake static keys and every call to AWS switched off. Nothing
# in this directory can reach an account, and nothing here is ever applied.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "offline"
  secret_key                  = "offline"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
HCL
cat >weak/versions.tf <<'HCL'
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
  }
}
HCL
cat >weak/main.tf <<'HCL'
# WEAK ON PURPOSE: a fixture for two scanners. It is never applied.
resource "aws_s3_bucket" "artifacts" {
  bucket = "bookstore-artifacts-example"
}

resource "aws_security_group" "admin" {
  name        = "bookstore-admin"
  description = "admin access"

  ingress {
    description = "ssh from anywhere"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_ebs_volume" "scratch" {
  availability_zone = "us-east-1a"
  size              = 10
}

resource "aws_instance" "bastion" {
  ami           = "ami-0123456789abcdef0"
  instance_type = "t2.nope"
}

variable "unused_region" {
  type    = string
  default = "us-east-1"
}

data "aws_iam_policy_document" "wildcard" {
  statement {
    effect    = "Allow"
    actions   = ["*"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "wildcard" {
  name   = "bookstore-wildcard"
  policy = data.aws_iam_policy_document.wildcard.json
}

# A cluster controller that may pass any role to EC2 and start instances.
data "aws_iam_policy_document" "controller" {
  statement {
    effect    = "Allow"
    actions   = ["iam:PassRole", "ec2:RunInstances"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "controller" {
  name   = "bookstore-controller"
  policy = data.aws_iam_policy_document.controller.json
}

# A role for a Kubernetes service account, trusting every service account.
resource "aws_iam_role" "irsa" {
  name = "bookstore-irsa"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = "arn:aws:iam::ACCOUNT_ID:oidc-provider/oidc.example.invalid" }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = { StringLike = { "oidc.example.invalid:sub" = "system:serviceaccount:*:*" } }
    }]
  })
}
HCL

echo '## step 1: Trivy config on the fixture'
run <<'CMD'
trivy config --quiet --format json --skip-dirs .terraform weak > trivy-weak.json
jq -r '.Results[]?.Misconfigurations[]? | "\(.ID) \(.Severity) \(.CauseMetadata.Resource)"' trivy-weak.json | sort
CMD

echo '## step 2: Checkov on the same fixture'
run <<'CMD'
checkov -d weak --framework terraform --compact --quiet --skip-path .terraform -o json 2>/dev/null > checkov-weak.json
jq -r '.summary | "passed \(.passed) failed \(.failed) skipped \(.skipped) checkov \(.checkov_version)"' checkov-weak.json
jq -r '.results.failed_checks[] | "\(.check_id) \(.resource)"' checkov-weak.json | sort
CMD

echo '## step 3: findings per resource, side by side'
run <<'CMD'
jq -rn --slurpfile t trivy-weak.json --slurpfile c checkov-weak.json '
  ([$t[0].Results[]?.Misconfigurations[]? | {r: (.CauseMetadata.Resource | sub("^data\\."; "")), tool: "trivy"}]
   + [$c[0].results.failed_checks[] | {r: .resource, tool: "checkov"}])
  | group_by(.r) | .[]
  | "\(.[0].r) trivy=\([.[] | select(.tool == "trivy")] | length) checkov=\([.[] | select(.tool == "checkov")] | length)"' | column -t
CMD

check "Trivy reports nothing on the wildcard policy document" test "$(jq '[.Results[]?.Misconfigurations[]? | select(.CauseMetadata.Resource | test("wildcard"))] | length' trivy-weak.json)" = 0
check "Checkov reports CKV_AWS_49 and CKV_AWS_1 on the wildcard policy document" test "$(jq '[.results.failed_checks[] | select(.check_id == "CKV_AWS_49" or .check_id == "CKV_AWS_1")] | length' checkov-weak.json)" = 2
check "both tools report the PassRole controller policy" test "$(jq '[.Results[]?.Misconfigurations[]? | select(.ID == "AWS-0342")] | length' trivy-weak.json)" = 1 -a "$(jq '[.results.failed_checks[] | select(.check_id == "CKV_AWS_110" and (.resource | test("controller")))] | length' checkov-weak.json)" = 1

echo '## step 4: the same wildcard policy written inline, scanned by each tool'
mkdir -p inline
cat >inline/main.tf <<'HCL'
resource "aws_iam_policy" "inline" {
  name = "inline-wildcard"
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "*", Resource = "*" }]
  })
}
HCL
run <<'CMD'
echo "trivy findings: $(trivy config --quiet --format json inline | jq '[.Results[]?.Misconfigurations[]?] | length')"
echo "checkov failed checks: $(checkov -d inline --framework terraform --quiet --compact -o json 2>/dev/null | jq '.summary.failed')"
CMD

echo '## step 5: the wildcard service-account trust on aws_iam_role.irsa, in each tool'
run <<'CMD'
echo "trivy findings on aws_iam_role.irsa: $(jq '[.Results[]?.Misconfigurations[]? | select(.CauseMetadata.Resource == "aws_iam_role.irsa")] | length' trivy-weak.json)"
echo "checkov failed checks on aws_iam_role.irsa: $(jq '[.results.failed_checks[] | select(.resource == "aws_iam_role.irsa")] | length' checkov-weak.json)"
CMD

check "neither tool reports the wildcard service-account trust" test "$(jq '[.Results[]?.Misconfigurations[]? | select(.CauseMetadata.Resource == "aws_iam_role.irsa")] | length' trivy-weak.json)" = 0 -a "$(jq '[.results.failed_checks[] | select(.resource == "aws_iam_role.irsa")] | length' checkov-weak.json)" = 0

echo '## step 6: the fix for the PassRole policy, one role and one service'
mkdir -p fixed-policy
cat >fixed-policy/main.tf <<'HCL'
data "aws_iam_policy_document" "controller" {
  statement {
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::ACCOUNT_ID:role/bookstore-node"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ec2.amazonaws.com"]
    }
  }
  statement {
    effect    = "Allow"
    actions   = ["ec2:RunInstances"]
    resources = ["arn:aws:ec2:us-east-1:ACCOUNT_ID:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/app"
      values   = ["bookstore"]
    }
  }
}

resource "aws_iam_policy" "controller" {
  name   = "bookstore-controller"
  policy = data.aws_iam_policy_document.controller.json
}
HCL
run <<'CMD'
echo "checkov failed checks: $(checkov -d fixed-policy --framework terraform --quiet --compact -o json 2>/dev/null | jq '.summary.failed')"
trivy config --quiet --format json fixed-policy | jq -r '.Results[]?.Misconfigurations[]? | "\(.ID) \(.Severity) \(.Title)"'
CMD

check "Checkov passes the scoped PassRole policy" test "$(checkov -d fixed-policy --framework terraform --quiet --compact -o json 2>/dev/null | jq '.summary.failed')" = 0

echo '## step 7: SARIF from each tool, the format a code-scanning upload reads'
run <<'CMD'
checkov -d weak --framework terraform --compact --quiet --skip-path .terraform -o sarif --output-file-path checkov-sarif >/dev/null 2>&1
trivy config --quiet --format sarif --skip-dirs .terraform --output trivy.sarif weak
echo "checkov: $(jq -r '.runs[0].tool.driver.name' checkov-sarif/results_sarif.sarif), $(jq '.runs[0].results | length' checkov-sarif/results_sarif.sarif) results"
echo "trivy: $(jq -r '.runs[0].tool.driver.name' trivy.sarif), $(jq '.runs[0].results | length' trivy.sarif) results"
CMD

echo '## step 8: a gate that fails on HIGH or CRITICAL, run on the weak fixture (deliberate: it must fail)'
run <<'CMD'
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --format json --skip-dirs .terraform weak | jq '[.Results[]?.Misconfigurations[]?] | length'
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform weak >/dev/null 2>&1; echo "trivy exit=$?"
CMD

trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform weak >/dev/null 2>&1
check "the HIGH,CRITICAL gate fails the weak fixture" test "$?" = 1

# The scanned module for parts 1 and 3. Written once, used twice.
mkdir -p mod/tests
cat >mod/versions.tf <<'HCL'
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
  }
}
HCL
cat >mod/main.tf <<'HCL'
variable "name" {
  type = string
}

variable "account_id" {
  type        = string
  description = "The 12-digit account the ARNs below are built for."
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be 12 digits."
  }
}

variable "kms_key_id" {
  type        = string
  description = "Key ID of the customer-managed KMS key for the bucket."
  validation {
    condition     = can(regex("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", var.kms_key_id))
    error_message = "kms_key_id must be a key ID, not an alias and not AES256."
  }
}

variable "tags" {
  type = map(string)
}

variable "oidc_provider" {
  type        = string
  description = "Host and path of the cluster's OIDC issuer."
}

variable "oidc_subject" {
  type        = string
  description = "Exactly one service account: system:serviceaccount:NAMESPACE:NAME."
  validation {
    condition     = !strcontains(var.oidc_subject, "*")
    error_message = "oidc_subject must name one service account, with no wildcard."
  }
}

resource "aws_s3_bucket" "this" {
  #checkov:skip=CKV_AWS_144:single-region artifact bucket, replication adds cost and no recovery objective needs it
  #checkov:skip=CKV_AWS_18:access logs go to the platform log bucket through the account baseline
  #checkov:skip=CKV2_AWS_61:artifacts are kept until the release is retired
  #checkov:skip=CKV2_AWS_62:no consumer reads bucket events
  bucket = var.name
  tags   = var.tags
}

resource "aws_s3_bucket_public_access_block" "this" {
  bucket                  = aws_s3_bucket.this.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "this" {
  bucket = aws_s3_bucket.this.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  bucket = aws_s3_bucket.this.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = "arn:aws:kms:us-east-1:${var.account_id}:key/${var.kms_key_id}"
    }
  }
}

resource "aws_iam_role" "reader" {
  name                 = "${var.name}-reader"
  permissions_boundary = "arn:aws:iam::${var.account_id}:policy/bookstore-boundary"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = "arn:aws:iam::${var.account_id}:oidc-provider/${var.oidc_provider}" }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${var.oidc_provider}:sub" = var.oidc_subject
          "${var.oidc_provider}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
  tags = var.tags
}
HCL
cat >mod/tests/bucket.tftest.hcl <<'HCL'
mock_provider "aws" {}

variables {
  name          = "bookstore-artifacts"
  account_id    = "000000000000"
  kms_key_id    = "11111111-2222-3333-4444-555555555555"
  tags          = { app = "bookstore", owner = "platform" }
  oidc_provider = "oidc.example.invalid"
  oidc_subject  = "system:serviceaccount:bookstore:catalog"
}

run "bucket_is_private_encrypted_and_versioned" {
  command = plan

  assert {
    condition     = [for r in aws_s3_bucket_server_side_encryption_configuration.this.rule : r.apply_server_side_encryption_by_default[0].sse_algorithm] == ["aws:kms"]
    error_message = "the bucket must use KMS encryption"
  }
  assert {
    condition     = aws_s3_bucket_public_access_block.this.block_public_policy && aws_s3_bucket_public_access_block.this.restrict_public_buckets
    error_message = "public access must stay blocked"
  }
  assert {
    condition     = aws_s3_bucket_versioning.this.versioning_configuration[0].status == "Enabled"
    error_message = "versioning must stay on"
  }
}

run "role_has_a_boundary_and_one_subject" {
  command = plan

  assert {
    condition     = aws_iam_role.reader.permissions_boundary == "arn:aws:iam::${var.account_id}:policy/bookstore-boundary"
    error_message = "the role must carry the permissions boundary"
  }
  assert {
    condition     = jsondecode(aws_iam_role.reader.assume_role_policy).Statement[0].Condition.StringEquals["${var.oidc_provider}:sub"] == "system:serviceaccount:bookstore:catalog"
    error_message = "the trust policy must pin one subject"
  }
}

run "a_wildcard_subject_is_refused" {
  command = plan

  variables {
    oidc_subject = "system:serviceaccount:*:*"
  }
  expect_failures = [var.oidc_subject]
}
HCL

echo '## step 9: the module that fixes it, with and without its inline skips'
mkdir -p mod-noskip
grep -v 'checkov:skip' mod/main.tf > mod-noskip/main.tf
run <<'CMD'
echo "without the skip comments:"
checkov -d mod-noskip --framework terraform --quiet --compact -o json 2>/dev/null | jq -r '.summary | "  passed \(.passed) failed \(.failed) skipped \(.skipped)"'
echo "with them:"
checkov -d mod --framework terraform --compact --skip-path .terraform -o json 2>/dev/null > checkov-mod.json
jq -r '.summary | "  passed \(.passed) failed \(.failed) skipped \(.skipped)"' checkov-mod.json
jq -r '.results.skipped_checks[] | "  \(.check_id) \(.check_result.suppress_comment)"' checkov-mod.json | sort
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform mod >/dev/null 2>&1; echo "trivy HIGH,CRITICAL gate on the module: exit=$?"
CMD

check "the skip comments carry four reasons and leave no failed check" test "$(jq '[.results.skipped_checks[] | select(.check_result.suppress_comment != "")] | length' checkov-mod.json)" = 4 -a "$(jq '.summary.failed' checkov-mod.json)" = 0
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform mod >/dev/null 2>&1
check "the HIGH,CRITICAL gate passes the module" test "$?" = 0

# ---------------------------------------------------------------------------
echo '## part 2: tflint on the weak fixture'
# ---------------------------------------------------------------------------
cat >weak/.tflint.hcl <<'HCL'
config {
  call_module_type = "none"
}

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
  version = "0.50.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}
HCL
echo '## step 10: install the aws ruleset at its pinned version, then lint'
run <<'CMD'
(cd weak && tflint --init 2>&1 | grep -v '^$')
CMD
run <<'CMD'
(cd weak && tflint --format compact; echo "tflint exit=$?")
CMD

check "tflint reports two issues" test "$(cd weak && tflint --format json | jq '.issues | length')" = 2

# ---------------------------------------------------------------------------
echo '## part 3: terraform test with a mock provider and command = plan'
# ---------------------------------------------------------------------------
echo '## step 11: the module'"'"'s tests, planned against a mock provider'
run <<'CMD'
(cd mod && terraform init -backend=false -no-color 2>&1 | grep -E 'Installing|Installed|Terraform has been successfully initialized')
CMD
run <<'CMD'
(cd mod && terraform test -no-color; echo "exit=$?")
CMD
run <<'CMD'
(cd mod && ls; test -e terraform.tfstate && echo "state file present" || echo "no state file: nothing was created")
CMD

echo '## step 12: a regression that drops KMS for AES256 (deliberate: the test must fail)'
mkdir -p mod-regressed/tests
sed 's/"aws:kms"/"AES256"/' mod/main.tf > mod-regressed/main.tf
cp mod/versions.tf mod-regressed/versions.tf
cp mod/tests/bucket.tftest.hcl mod-regressed/tests/bucket.tftest.hcl
run <<'CMD'
(cd mod-regressed && terraform init -backend=false -no-color >/dev/null 2>&1; terraform test -no-color; echo "exit=$?")
CMD

check "the module's three test runs pass" bash -c 'cd mod && terraform test -no-color 2>&1 | grep -q "Success! 3 passed, 0 failed"'
check "the regressed module fails its test" bash -c 'cd mod-regressed && ! terraform test -no-color >/dev/null 2>&1'

# ---------------------------------------------------------------------------
echo '## part 4: an offline plan, read with terraform show -json'
# ---------------------------------------------------------------------------
cp -R weak weak-plan && rm -rf weak-plan/.tflint.hcl
echo '## step 13: plan the weak fixture with no account, and save the plan'
run <<'CMD'
(cd weak-plan && terraform init -backend=false -no-color 2>&1 | grep -E 'Installed|successfully initialized'
terraform plan -no-color -out=tfplan 2>&1 | grep -E '^Plan:|^Saved'
terraform show -json tfplan > plan.json)
CMD

echo '## step 14: what the plan would do, by address'
run <<'CMD'
jq -r '.resource_changes[] | "\(.change.actions | join(",")) \(.address)"' weak-plan/plan.json | sort
CMD

cat >plan-guard.jq <<'JQ'
# One line per violation. Reads the JSON of a saved plan.
def arr: if type == "array" then . else [.] end;
.resource_changes[]
| select(.change.actions | index("create") or index("update"))
| .address as $a
| .change.after as $x
| (
    if .type == "aws_iam_role" and $x.permissions_boundary == null
    then "\($a): no permissions boundary" else empty end
  ),
  (
    if .type == "aws_iam_role"
    then ($x.assume_role_policy | fromjson | .Statement[]
          | (.Condition // {}) | to_entries[] | .value | to_entries[]
          | select(.key | endswith(":sub")) | select(.value | arr | any(contains("*")))
          | "\($a): trust policy accepts a wildcard subject")
    else empty end
  ),
  (
    if .type == "aws_iam_policy"
    then ($x.policy | fromjson | .Statement[] | select(.Effect == "Allow")
          | select((.Action | arr | any(. == "*" or . == "iam:*"))
                   or ((.Action | arr | index("iam:PassRole")) and (.Resource | arr | index("*"))))
          | "\($a): allows \(.Action | arr | join(",")) on \(.Resource | arr | join(","))")
    else empty end
  )
JQ
echo '## step 15: a guardrail over the plan JSON, for what both scanners missed (deliberate: it must find violations)'
run <<'CMD'
jq -r -f plan-guard.jq weak-plan/plan.json | sort
CMD

check "the plan guardrail finds four violations, two of them on a role the scanners passed" test "$(jq -r -f plan-guard.jq weak-plan/plan.json | wc -l | tr -d ' ')" = 4

# ---------------------------------------------------------------------------
echo '## part 5: secrets out of state, moved blocks and import blocks, on a kind cluster you own'
# ---------------------------------------------------------------------------
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) have_cluster=1 ;;
  *) echo "kubectl context is '${ctx:-none}', not kind-*: part 5 is skipped" ;;
esac

if [ "$have_cluster" = 1 ]; then
echo "## part 5, step 0: the context is $ctx, a kind cluster"
kubectl delete ns p10-07-app p10-07-clickops --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1

mkdir -p k8s && cd k8s || exit 1
export TF_VAR_kube_context="$ctx" TF_VAR_kube_config="${KUBECONFIG:-$HOME/.kube/config}"
pw_a=$(head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n')
pw_b=$(head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n')
export TF_VAR_db_password="$pw_a" TF_VAR_db_password_eph="$pw_b"

cat >versions.tf <<'HCL'
terraform {
  required_version = ">= 1.11"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "3.9.1"
    }
  }
}

variable "kube_context" {
  type = string
}

variable "kube_config" {
  type = string
}

provider "kubernetes" {
  config_path    = var.kube_config
  config_context = var.kube_context
}
HCL

# write_main NAME: main.tf with the namespace resource called NAME.
write_main() {
cat >main.tf <<HCL
variable "db_password" {
  type      = string
  sensitive = true
}

variable "db_password_eph" {
  type      = string
  sensitive = true
  ephemeral = true
}

resource "kubernetes_namespace_v1" "$1" {
  metadata {
    name = "p10-07-app"
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }
}

# The secret as an ordinary argument: the value lands in the plan and the state.
resource "kubernetes_secret_v1" "in_state" {
  metadata {
    name      = "db-in-state"
    namespace = kubernetes_namespace_v1.$1.metadata[0].name
  }
  data = {
    password = var.db_password
  }
}

# The same kind of secret as a write-only argument fed by an ephemeral variable.
resource "kubernetes_secret_v1" "write_only" {
  metadata {
    name      = "db-write-only"
    namespace = kubernetes_namespace_v1.$1.metadata[0].name
  }
  data_wo = {
    password = var.db_password_eph
  }
  data_wo_revision = 1
}

# A generated value that never exists outside the apply that uses it.
ephemeral "random_password" "api" {
  length = 24
}

resource "kubernetes_secret_v1" "generated" {
  metadata {
    name      = "api-generated"
    namespace = kubernetes_namespace_v1.$1.metadata[0].name
  }
  data_wo = {
    token = ephemeral.random_password.api.result
  }
  data_wo_revision = 1
}
HCL
}
write_main app

echo '## part 5, step 1: init, then plan to a saved file and read it as JSON'
run <<'CMD'
terraform init -no-color 2>&1 | grep -E 'Installing|Installed|successfully initialized'
terraform plan -no-color -out=tfplan 2>&1 | grep -E '^Plan:|^Saved'
terraform show -json tfplan > plan.json
CMD

echo '## part 5, step 2: where the two secret values appear in the plan file'
run <<'CMD'
echo "lines holding the ordinary secret:    $(grep -c -F "$pw_a" plan.json)"
echo "lines holding the write-only secret:  $(grep -c -F "$pw_b" plan.json)"
jq -r '.resource_changes[] | select(.type == "kubernetes_secret_v1") | "\(.address) after_sensitive=\(.change.after_sensitive | tojson)"' plan.json
CMD

echo '## part 5, step 3: apply the saved plan, then look in the state'
run <<'CMD'
terraform apply -no-color tfplan 2>&1 | grep -E '^Apply complete|Error'
terraform state pull > state.json
echo "lines holding the ordinary secret:    $(grep -c -F "$pw_a" state.json)"
echo "lines holding the write-only secret:  $(grep -c -F "$pw_b" state.json)"
CMD

echo '## part 5, step 4: the generated value, which only the cluster ever held'
run <<'CMD'
gen=$(kubectl -n p10-07-app get secret api-generated -o jsonpath='{.data.token}' | base64 -d)
echo "generated token length in the cluster: ${#gen}"
echo "lines holding it in the state: $(grep -c -F "$gen" state.json)"
echo "write-only secret value in the cluster matches what was supplied: $([ "$(kubectl -n p10-07-app get secret db-write-only -o jsonpath='{.data.password}' | base64 -d)" = "$pw_b" ] && echo yes || echo no)"
CMD

echo '## part 5, step 5: what the state records about each secret'
run <<'CMD'
jq -r '.resources[] | select(.type == "kubernetes_secret_v1") | .instances[0].attributes | "\(.metadata[0].name) data_keys=\((.data // {}) | keys | length) data_wo_in_state=\(.data_wo | tostring) revision=\(.data_wo_revision)"' state.json | sort
terraform show -no-color | grep -E '^# kubernetes_secret_v1|^ +(data|data_wo) +='
CMD

echo '## part 5, step 5b: the namespace'"'"'s Pod Security labels, in the cluster and in the state'
run <<'CMD'
kubectl get ns p10-07-app -o jsonpath='{.metadata.labels}'; echo
jq -c '.resources[] | select(.type == "kubernetes_namespace_v1") | .instances[0].attributes.metadata[0].labels' state.json
CMD

check "the ordinary secret is in the plan file" test "$(grep -c -F "$pw_a" plan.json)" -gt 0
check "the ordinary secret is in the state" test "$(grep -c -F "$pw_a" state.json)" -gt 0
check "the write-only secret is not in the plan file" test "$(grep -c -F "$pw_b" plan.json)" = 0
check "the write-only secret is not in the state" test "$(grep -c -F "$pw_b" state.json)" = 0

echo '## part 5, step 6: rename the namespace in code with no moved block (deliberate: a plan only, never applied)'
write_main bookstore
run <<'CMD'
terraform plan -no-color -out=rename.tfplan 2>&1 | grep -E '^Plan:|will be destroyed|will be created'
terraform show -json rename.tfplan | jq -r '.resource_changes[] | select(.type == "kubernetes_namespace_v1") | "\(.address) \(.change.actions | join(",")) \(.action_reason // "")"' | sort
CMD

echo '## part 5, step 7: the same rename with a moved block'
cat >moved.tf <<'HCL'
moved {
  from = kubernetes_namespace_v1.app
  to   = kubernetes_namespace_v1.bookstore
}
HCL
uid_before=$(kubectl get ns p10-07-app -o jsonpath='{.metadata.uid}')
run <<'CMD'
terraform plan -no-color -out=moved.tfplan 2>&1 | grep -E '^Plan:|has moved|No changes'
terraform apply -no-color moved.tfplan 2>&1 | grep -E '^Apply complete|Error'
CMD
uid_after=$(kubectl get ns p10-07-app -o jsonpath='{.metadata.uid}')
check "the namespace kept its UID across the rename" test -n "$uid_before" -a "$uid_before" = "$uid_after"

echo '## part 5, step 8: adopt a namespace somebody created by hand, with an import block'
run <<'CMD'
kubectl create namespace p10-07-clickops
kubectl label namespace p10-07-clickops pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
CMD
cat >import.tf <<'HCL'
import {
  to = kubernetes_namespace_v1.clickops
  id = "p10-07-clickops"
}
HCL
uid_click=$(kubectl get ns p10-07-clickops -o jsonpath='{.metadata.uid}')
run <<'CMD'
terraform plan -no-color -generate-config-out=generated.tf 2>&1 | grep -E '^Plan:|Error|Warning'
cat generated.tf
kubectl get ns p10-07-clickops --show-labels
CMD
check "the generated config records no labels although the cluster has the restricted label" bash -c 'grep -q "labels *= null" generated.tf && [ "$(kubectl get ns p10-07-clickops -o jsonpath="{.metadata.labels.pod-security\\.kubernetes\\.io/enforce}")" = restricted ]'

echo '## part 5, step 9: plan the import, apply it, and plan again'
run <<'CMD'
terraform plan -no-color -out=import.tfplan 2>&1 | grep -E '^Plan:|will be imported|No changes'
terraform apply -no-color import.tfplan 2>&1 | grep -E '^Apply complete|Error'
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
CMD
uid_click_after=$(kubectl get ns p10-07-clickops -o jsonpath='{.metadata.uid}')
check "the imported namespace kept its UID" test -n "$uid_click" -a "$uid_click" = "$uid_click_after"

echo '## part 5, step 9b: put the Pod Security labels into the imported resource by hand, then plan'
cat >generated.tf <<'HCL'
resource "kubernetes_namespace_v1" "clickops" {
  wait_for_default_service_account = false
  metadata {
    name = "p10-07-clickops"
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }
}
HCL
run <<'CMD'
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:|labels'; echo "plan exit=${PIPESTATUS[0]}"
terraform apply -no-color -auto-approve 2>&1 | grep -E '^Apply complete|Error'
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
kubectl get ns p10-07-clickops --show-labels
CMD

echo '## part 5, step 10: destroy what Terraform manages, and confirm nothing is left'
run <<'CMD'
terraform destroy -auto-approve -no-color 2>&1 | grep -E '^Destroy complete|Error'
kubectl delete ns p10-07-app p10-07-clickops --ignore-not-found --wait=true --timeout=120s
kubectl get ns --no-headers | grep -c p10-07 || true
CMD
cd "$work" || exit 1
fi

# ---------------------------------------------------------------------------
echo '## summary'
# ---------------------------------------------------------------------------
echo "checks failed: $fails"
[ "$fails" = 0 ]
exit $?
