#!/usr/bin/env bash
# Chapter 10.09: Terraform modules, the alternatives and node images, offline.
# Tier A. The script makes and deletes its own one-node kind cluster, so run it
# with no cluster (the runner job's cluster=none).
#
# What it shows, with no cloud account anywhere:
#   Part 1  A module made usable: tflint, terraform-docs, the module's tests
#           (one run per example, on mock providers), a git tag, a root that
#           consumes the tag with its own test, and a planted breaking change to
#           an output that the module's tests and the consumer's test both catch.
#   Part 2  pre-commit running terraform fmt, validate, tflint and terraform-docs.
#   Part 3  An apply and a destroy against a moto server (an emulator, in a
#           container with a read-only root), and one thing the emulator gets wrong.
#   Part 4  OpenTofu 1.13.12: the same module tests, a syntax Terraform accepts
#           and OpenTofu does not, and an encrypted state file.
#   Part 5  AWS CDK: cdk synth, offline, of the bucket and role of Part 3.
#   Part 6  Node images: a Packer docker build, cloud-init schema on a good and a
#           planted bad user-data file, and ansible-playbook run twice against a
#           kind node container (changed, then not).
#
# Cluster. Part 6 creates one kind cluster, p10-09-node, from a config that
# keeps the PodSecurity admission config of cluster-restricted-default.yaml. The
# kubeadm patch also sets etcd unsafe-no-fsync: a lab cluster is disposable and
# a runner's disk is slow, so never copy that setting to a cluster you keep. The
# script runs no Pod; the node container is only the host Ansible configures.
# It refuses a remote Docker engine and deletes the cluster on exit. The kubectl
# context must start with kind-.
#
# Containers. Moto (Part 3) runs from an image pinned by digest, with a read-only
# root, no capabilities, no new privileges, a memory limit and its port published
# on 127.0.0.1 only. Packer's base image is pinned by digest. Nothing here
# reaches a cloud: the AWS provider uses fake keys and moto endpoints, the mock
# providers run in memory, and cdk synth is given an account and region.
#
# Downloads. Every tool is fetched at a pinned release and checked against the
# SHA-256 the release publishes; a mismatch stops the script before the file is
# used. Python tools install with pip --require-hashes from a lock file, the
# npm packages are checked against their published sha512 before install, and
# the Ansible collections against Galaxy's sha256. Not pinned by hash: the
# registry modules and providers terraform init resolves (the lock file of a
# real root does that), the Packer plugin's own checks, and the apt packages
# Packer installs (apt checks signatures; the versions print in the transcript).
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

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/bookstore-platform/terraform/module-authoring"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
[ -d "$SRC/modules/cluster" ] && [ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl unzip tar jq git python3 node npm openssl; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 13))' || { echo "python3 3.13 or newer is needed (ansible-core 2.22)" >&2; exit 2; }

CLUSTER=p10-09-node
NODE=$CLUSTER-control-plane
MOTO=p10-09-moto
MOTO_IMAGE=motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219 # 5.2.7
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
MOTO_PORT=5055
BUILT=p10-09/node-image:0.1.0

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin cache-tf cache-tofu
export PATH="$work/bin:$work/venv/bin:$PATH" TF_IN_AUTOMATION=1 TF_INPUT=0 CHECKPOINT_DISABLE=1 PYTHONWARNINGS=ignore
export TF_PLUGIN_CACHE_DIR="$work/cache-tf" PACKER_PLUGIN_PATH="$work/packer-plugins" PACKER_CONFIG_DIR="$work/packer-config" PACKER_NO_COLOR=1
export ANSIBLE_COLLECTIONS_PATH="$work/collections" ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0
export CDK_DISABLE_VERSION_CHECK=1 KUBECONFIG="$work/kubeconfig" PRE_COMMIT_HOME="$work/pre-commit-home"
# OpenTofu keeps its own provider cache: its registry signs different archives.
tofu() { TF_PLUGIN_CACHE_DIR="$work/cache-tofu" command tofu "$@"; }

have_cluster=0 have_moto=0 have_image=0
cleanup() {
  [ "$have_moto" = 1 ] && docker rm -f "$MOTO" >/dev/null 2>&1
  [ "$have_cluster" = 1 ] && kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  [ "$have_image" = 1 ] && docker rmi "$BUILT" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# peak_rss COMMAND...: run it and print the largest resident set of any process it started (MiB).
peak_rss() {
  python3 - "$@" <<'PY'
import resource, subprocess, sys
r = subprocess.run(sys.argv[1:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
kb = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
mib = kb / 1024 if sys.platform != "darwin" else kb / 1048576
print("%s: peak resident set %.0f MiB, exit %d" % (" ".join(sys.argv[1:3]), mib, r.returncode))
PY
}

# ---------------------------------------------------------------------------
echo '## step 0: the tools, at pinned releases, each checked against a published checksum'
# ---------------------------------------------------------------------------
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fetch URL SHA256 FILE: download, and on a mismatch delete the file and fail.
fetch() {
  curl -fsSL --retry 3 -o "$3" "$1" || { echo "download failed: $1" >&2; rm -f "$3"; return 1; }
  local got; got=$(sha256_of "$3")
  if [ "$got" != "$2" ]; then echo "SHA-256 mismatch for $3: published $2, got $got" >&2; rm -f "$3"; return 1; fi
  echo "verified $3 sha256 $2"
}

TF_V=1.17.3 TOFU_V=1.13.12 TFLINT_V=0.66.0 DOCS_V=0.25.1 PACKER_V=1.16.3 PLUGIN_V=1.1.5 KIND_V=0.33.0
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    os=linux; arch=amd64
    tf_sha=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
    tofu_sha=8b3aaaedb04ee0744419d9af85b19f86f7c2e9573c1624bb6cadd3d7ed4634db
    tl_sha=22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e
    docs_sha=246f1a3211c9dbbed4c4af82b856dbd40acda78816ac8cdb5203c2869b659c76
    pk_sha=9d625866a239583652e6ea210234abfd6416a27459cd482e5a03a845b9726d6c
    pl_sha=a91ee2d2f066bed7f8912e5f8d6bb0204df7e07bcbc6723e03b8b4d6437d790f
    kind_sha=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d ;;
  Linux-aarch64|Linux-arm64)
    os=linux; arch=arm64
    tf_sha=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db
    tofu_sha=b7e63253f186194c3b6f3a394dc6b80ee3eda728d65014997cc38cec9d40f6cc
    tl_sha=1105a0a5ddee7cdac7957a3475571a946b839192ea1bc0c722c6c4686001067e
    docs_sha=a5b4b1ae887138fe1c617fe4e1aea272511d9a7ffc2cf98b0a2aacd87b348b56
    pk_sha=47f27ba2f2b313fc259e549d6bf9512b8f2a10fda9fdf4abd6aff8f267e7a032
    pl_sha=f4d3e0f8a0754117e6d0e7dc406d96ddba11ae949fad68cfebb596e2c6ba7227
    kind_sha=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 ;;
  Darwin-arm64)
    os=darwin; arch=arm64
    tf_sha=1ec818694f4905a016f34daf131ea6e8a058d1c8fb031eca3b63a19d1f22d184
    tofu_sha=bf62a19ec5c3b3fbaf7209240abdb6a93e0d446b105977a82c37734799c52151
    tl_sha=859b26af07ead7e65cee7eec9d050b2e2571dc28395b7a39191cae088cd67803
    docs_sha=b2d2c6a618f331cacb2f766102a8e917fec758bca9573e3e539a799ae4bce225
    pk_sha=ff6184d8c9c633c177d6b6e96965cf735fdfb797d9401d14ab0d7644850a2e08
    pl_sha=bec480ea6d8592a24874acdafe84c76c4fe1a81c0711b1ebb292e1e7498a7f61
    kind_sha=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f ;;
  *) echo "no pinned download for $(uname -s)-$(uname -m); the checksums are on each release page" >&2; exit 2 ;;
esac
HC=https://releases.hashicorp.com
fetch "$HC/terraform/$TF_V/terraform_${TF_V}_${os}_${arch}.zip" "$tf_sha" tf.zip || exit 2
unzip -oq tf.zip terraform -d bin
fetch "https://github.com/opentofu/opentofu/releases/download/v$TOFU_V/tofu_${TOFU_V}_${os}_${arch}.zip" "$tofu_sha" tofu.zip || exit 2
unzip -oq tofu.zip tofu -d bin
fetch "https://github.com/terraform-linters/tflint/releases/download/v$TFLINT_V/tflint_${os}_${arch}.zip" "$tl_sha" tflint.zip || exit 2
unzip -oq tflint.zip tflint -d bin
fetch "https://github.com/terraform-docs/terraform-docs/releases/download/v$DOCS_V/terraform-docs-v$DOCS_V-$os-$arch.tar.gz" "$docs_sha" docs.tgz || exit 2
tar -xzf docs.tgz -C bin terraform-docs
fetch "$HC/packer/$PACKER_V/packer_${PACKER_V}_${os}_${arch}.zip" "$pk_sha" packer.zip || exit 2
unzip -oq packer.zip packer -d bin
fetch "$HC/packer-plugin-docker/$PLUGIN_V/packer-plugin-docker_${PLUGIN_V}_${os}_${arch}.zip" "$pl_sha" plugin.zip || exit 2
mkdir plugin && unzip -oq plugin.zip -d plugin
packer plugins install --path "plugin/packer-plugin-docker_v${PLUGIN_V}_x5.0_${os}_${arch}" github.com/hashicorp/docker >/dev/null 2>&1 || { echo "packer plugin install failed" >&2; exit 2; }
fetch "https://github.com/kubernetes-sigs/kind/releases/download/v$KIND_V/kind-$os-$arch" "$kind_sha" bin/kind || exit 2
chmod +x bin/kind

# Python tools from a hash-pinned lock file (ansible-core 2.22.1, pre-commit 4.7.0).
python3 -m venv venv && venv/bin/pip install -q --disable-pip-version-check --require-hashes -r "$SRC/tools/requirements.txt" >/dev/null 2>&1 || { echo "pip install of the locked tools failed" >&2; exit 2; }
# Ansible collections from Galaxy, each checked against Galaxy's published sha256.
GAL=https://galaxy.ansible.com/api/v3/plugin/ansible/content/published/collections/artifacts
fetch "$GAL/community-library_inventory_filtering_v1-1.1.5.tar.gz" cbb9e86c5b1720df21e940cedcd2f3e1226c38262623e090a883712610733851 lif.tgz || exit 2
fetch "$GAL/community-docker-5.4.2.tar.gz" d8aed3c4f2abe9db0d5495baefa4abdf6cba2a62e43119636af06dd819a75700 docker-col.tgz || exit 2
ansible-galaxy collection install --no-deps -p collections ./lif.tgz ./docker-col.tgz >/dev/null 2>&1 || { echo "collection install failed" >&2; exit 2; }
echo

run <<'CMD'
terraform version | head -1; tofu version | head -1; tflint --version | head -1
terraform-docs --version; packer version; kind version
ansible --version | head -1; pre-commit --version; ansible-galaxy collection list 2>/dev/null | grep community
CMD

# ---------------------------------------------------------------------------
echo '## part 1: a module made usable'
# ---------------------------------------------------------------------------
cp -R "$SRC" repo && cd repo || exit 1
git init -q -b main && git config user.email lab@example.invalid && git config user.name lab && git config commit.gpgsign false

echo '## step 1: the module is a directory with the standard files, and its own examples and tests'
run <<'CMD'
find modules/cluster -type f -not -path '*/.terraform/*' | sort
CMD

echo '## step 2: terraform init, then tflint with the terraform ruleset set to "all"'
run <<'CMD'
terraform -chdir=modules/cluster init -no-color 2>&1 | grep -E 'Installed|Using|Terraform has been' | sed 's/^- //'
tflint --chdir=modules/cluster --format compact; echo "tflint exit=$?"
CMD

echo '## step 3: terraform-docs fills the README. Before it runs, the check fails (deliberate: a stale README)'
run <<'CMD'
terraform-docs modules/cluster --output-check; echo "exit=$?"
terraform-docs modules/cluster
terraform-docs modules/cluster --output-check; echo "exit=$?"
grep -c '^| <a name' modules/cluster/README.md
grep -A4 '## Inputs' modules/cluster/README.md | cut -c1-150
CMD

echo '## step 4: terraform test, one run per example on mock providers (10.07 Part 3 explains the mock)'
run <<'CMD'
terraform -chdir=modules/cluster test -no-color
CMD
check 'the module tests pass on Terraform 1.17.3' sh -c 'terraform -chdir=modules/cluster test -no-color >/dev/null 2>&1'

echo '## step 5: commit, tag v1.0.0, and consume the tag from a separate root'
git add -A >/dev/null && git commit -qm 'cluster module v1.0.0' && git tag v1.0.0
mkdir -p ../consumer/tests && cd ../consumer || exit 1
cat >main.tf <<HCL
terraform {
  required_version = ">= 1.9.0, < 2.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

module "cluster" {
  source = "git::file://$work/repo//modules/cluster?ref=v1.0.0"

  cluster_name = "bookstore-prod"
  region       = "us-east-1"
  vpc_cidr     = "10.60.0.0/16"
}

output "cluster_name" {
  description = "Name of the cluster this root manages."
  value       = module.cluster.cluster_name
}

output "kubeconfig_command" {
  description = "How the on-call engineer reaches it."
  value       = module.cluster.kubeconfig_command
}
HCL
# The consumer keeps its own mocks: they are the root's fixture, not the module's.
{ sed -n '/^mock_provider "aws"/,/^mock_provider "cloudinit"/p' "$work/repo/modules/cluster/tests/module.tftest.hcl"
cat <<'HCL'

run "reads_the_outputs_it_depends_on" {
  command = plan

  assert {
    condition     = output.cluster_name == "bookstore-prod"
    error_message = "the root must see the cluster name the module was given"
  }

  assert {
    condition     = endswith(output.kubeconfig_command, "--name bookstore-prod")
    error_message = "the kubeconfig command must end with the cluster name"
  }
}
HCL
} >tests/consumer.tftest.hcl
run <<'CMD'
grep -n 'ref=' main.tf
terraform init -no-color 2>&1 | grep -E 'Downloading git|Terraform has been'
terraform test -no-color
CMD
check 'the consumer test passes against v1.0.0' sh -c 'terraform test -no-color >/dev/null 2>&1'

echo '## step 6: a planted breaking change (deliberate): kubeconfig_command is renamed kubeconfig, and the author tags it as a minor release'
cd "$work/repo" || exit 1
sed -i.bak 's/^output "kubeconfig_command"/output "kubeconfig"/' modules/cluster/outputs.tf && rm modules/cluster/outputs.tf.bak
run <<'CMD'
git diff --stat | tail -1
terraform -chdir=modules/cluster test -no-color 2>&1 | grep -E 'Error|Unsupported|fail|Failure' | sort | uniq -c
CMD
check "the module's own tests catch the rename" sh -c '! terraform -chdir=modules/cluster test -no-color >/dev/null 2>&1'
git commit -qam 'rename output kubeconfig_command to kubeconfig' && git tag v1.1.0
cd "$work/consumer" || exit 1
sed -i.bak 's/?ref=v1.0.0/?ref=v1.1.0/' main.tf && rm main.tf.bak
run <<'CMD'
grep -n 'ref=' main.tf
terraform init -upgrade -no-color 2>&1 | grep -E 'Downloading git|Terraform has been'
terraform test -no-color 2>&1 | grep -E 'Error|Unsupported|does not have|fail|Failure' | sort | uniq -c
CMD
check "the consumer's test catches the tag it should not take" sh -c '! terraform test -no-color >/dev/null 2>&1'
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## part 2: pre-commit runs fmt, validate, tflint and terraform-docs'
# ---------------------------------------------------------------------------
cd "$work/repo" && git reset -q --hard v1.0.0 && git tag -d v1.1.0 >/dev/null || exit 1
echo '## step 7: all four hooks pass on the tagged module'
run <<'CMD'
pre-commit run --all-files
CMD
check 'pre-commit passes on v1.0.0' sh -c 'pre-commit run --all-files >/dev/null 2>&1'
echo '## step 8: a badly formatted file stops the commit (deliberate)'
sed -i.bak 's/^  required_version = /  required_version   = /' modules/cluster/versions.tf && rm modules/cluster/versions.tf.bak
run <<'CMD'
pre-commit run --all-files 2>&1 | grep -E 'Passed|Failed|^[+-] +required_version'
CMD
check 'pre-commit refuses an unformatted file' sh -c '! pre-commit run --all-files >/dev/null 2>&1'
git checkout -q -- . && git clean -fdq
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## part 3: an apply against an emulator (moto, 5.2.7). This is emulation, not AWS.'
# ---------------------------------------------------------------------------
# Refuse a container or image of these names that already exists: cleanup removes only what this run made.
docker inspect "$MOTO" >/dev/null 2>&1 && { echo "$MOTO already exists; remove it or choose another name" >&2; exit 2; }
docker image inspect "$BUILT" >/dev/null 2>&1 && { echo "image $BUILT already exists; remove it or choose another tag" >&2; exit 2; }
have_moto=1 have_image=1
docker run -d --name "$MOTO" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  --memory 512m --pids-limit 256 --user 65534:65534 -p "127.0.0.1:$MOTO_PORT:5000" "$MOTO_IMAGE" >/dev/null 2>&1 || { echo "could not start moto" >&2; exit 2; }
for _ in $(seq 1 30); do curl -fs "http://127.0.0.1:$MOTO_PORT/moto-api/" >/dev/null 2>&1 && break; sleep 1; done
echo '## step 9: apply a bucket, versioning, a KMS key and default encryption, a public access block, a role, an inline policy and a bucket policy'
cp -R "$SRC/emulator" emulator && cd emulator || exit 1
run <<'CMD'
terraform init -no-color 2>&1 | grep -E 'Terraform has been'
terraform apply -auto-approve -no-color 2>&1 | grep -E 'Creation complete|Apply complete'
terraform state list | grep -v '^data\.'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p10-09-moto
CMD
check 'eight resources applied to moto' sh -c 'test "$(terraform state list | grep -vc ^data.)" = 8'

echo '## step 10: what the emulator gets wrong (the bucket denies plain HTTP; moto 5.2.7 ignores the condition)'
cat >"$work/probe.py" <<'PY'
import json, boto3
from botocore.exceptions import ClientError
s3 = boto3.client("s3", endpoint_url="http://localhost:5000", aws_access_key_id="test",
                  aws_secret_access_key="test", region_name="us-east-1")
B = "p10-09-artifacts"
def policy(flag):
    return json.dumps({"Version": "2012-10-17", "Statement": [{
        "Effect": "Deny", "Principal": "*", "Action": "s3:*",
        "Resource": ["arn:aws:s3:::%s" % B, "arn:aws:s3:::%s/*" % B],
        "Condition": {"Bool": {"aws:SecureTransport": flag}}}]})
def put(label):
    try:
        code = s3.put_object(Bucket=B, Key="k", Body=b"x")["ResponseMetadata"]["HTTPStatusCode"]
    except ClientError as e:
        code = e.response["Error"]["Code"]
    print("%-52s %s" % (label, code))
s3.delete_bucket_policy(Bucket=B); put("no policy, plain http:")
s3.put_bucket_policy(Bucket=B, Policy=policy("false")); put("deny when not TLS, plain http (AWS: denied):")
s3.put_bucket_policy(Bucket=B, Policy=policy("true")); put("deny when TLS, plain http (AWS: no deny applies):")
# Leave the bucket as Terraform expects to destroy it: no policy, no object versions.
s3.delete_bucket_policy(Bucket=B)
for v in s3.list_object_versions(Bucket=B).get("Versions", []):
    s3.delete_object(Bucket=B, Key=v["Key"], VersionId=v["VersionId"])
PY
run <<'CMD'
docker exec -i p10-09-moto python - < "$work/probe.py"
CMD

echo '## step 11: destroy, and confirm nothing is left in the emulator'
run <<'CMD'
terraform state list | grep -vc '^data\.'
terraform plan -destroy -no-color 2>&1 | grep -E 'has been deleted|^Plan:'
terraform destroy -auto-approve -no-color 2>&1 | grep -E 'Destroy complete'
terraform state list | wc -l
docker exec p10-09-moto python -c "import boto3; print('buckets left:', len(boto3.client('s3', endpoint_url='http://localhost:5000', aws_access_key_id='test', aws_secret_access_key='test', region_name='us-east-1').list_buckets()['Buckets']))"
CMD
check 'state is empty after destroy' sh -c 'test "$(terraform state list | wc -l)" = 0'
docker rm -f "$MOTO" >/dev/null 2>&1
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## part 4: OpenTofu 1.13.12'
# ---------------------------------------------------------------------------
cp -R "$SRC/modules/cluster" tofu-cluster
echo '## step 12: the same module tests, unchanged, under tofu test'
run <<'CMD'
tofu -chdir=tofu-cluster init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu -chdir=tofu-cluster test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|^tests'
CMD
tofu_module_ok() { tofu -chdir=tofu-cluster test -no-color >/dev/null 2>&1; }
check 'the module tests pass on OpenTofu 1.13.12' tofu_module_ok

echo '## step 12b: the same file without its four mock_resource defaults. Terraform passes, OpenTofu fails (deliberate)'
mkdir tofu-bare terraform-bare && cp -R tofu-cluster/. tofu-bare/ && cp -R repo/modules/cluster/. terraform-bare/
for d in tofu-bare terraform-bare; do sed '/^  mock_resource /,/^  }$/d' "$SRC/modules/cluster/tests/module.tftest.hcl" >"$d/tests/module.tftest.hcl"; done
run <<'CMD'
terraform -chdir=terraform-bare test -no-color 2>&1 | grep -E '^Success|^Failure'
tofu -chdir=tofu-bare test -no-color 2>&1 | grep -E 'invalid ARN|^Failure|^Success' | sed -E 's/\([A-Za-z0-9]+\)/(random)/' | sort | uniq -c
CMD

echo '## step 13: a test with override_during (Terraform 1.11 and later) runs on Terraform and is refused by OpenTofu (deliberate)'
mkdir -p diverge && cat >diverge/diverge.tftest.hcl <<'HCL'
mock_provider "aws" {}

run "override_during_plan" {
  command = plan

  override_resource {
    target          = aws_s3_bucket.example
    override_during = plan
    values          = { arn = "arn:aws:s3:::example" }
  }
}
HCL
cat >diverge/main.tf <<'HCL'
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}

resource "aws_s3_bucket" "example" {
  bucket = "p10-09-diverge"
}
HCL
run <<'CMD'
terraform -chdir=diverge init -no-color 2>&1 | grep -E 'Terraform has been'
terraform -chdir=diverge test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|Unsupported|not expected'
tofu -chdir=diverge init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu -chdir=diverge test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|Unsupported|not expected'
CMD

echo '## step 14: state encryption: OpenTofu writes the state encrypted, Terraform has no such block'
cp -R "$SRC/opentofu" enc && cd enc || exit 1
export TF_VAR_state_passphrase='lab-only-passphrase-0123456789'
run <<'CMD'
tofu init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu apply -auto-approve -no-color 2>&1 | grep -E 'Apply complete'
jq -r 'keys | join(" ")' terraform.tfstate
echo "plaintext hits in the state file: $(grep -c bookstore-secret-value terraform.tfstate)"
tofu state list
terraform validate -no-color 2>&1 | grep -E 'Error|Unsupported block' | head -2
CMD
check 'the encrypted state file holds no plaintext' sh -c '! grep -q bookstore-secret-value terraform.tfstate'
unset TF_VAR_state_passphrase
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## part 5: AWS CDK, synthesised offline'
# ---------------------------------------------------------------------------
# npm packages are checked against the sha512 the registry publishes before they install.
npm_fetch() { # name version integrity
  npm pack --silent "$1@$2" >/dev/null 2>&1 || return 1
  local f; f=$(ls "$1"-"$2".tgz 2>/dev/null) || return 1
  local got; got="sha512-$(openssl dgst -sha512 -binary "$f" | openssl base64 -A)"
  if [ "$got" != "$3" ]; then echo "integrity mismatch for $f: published $3, got $got" >&2; rm -f "$f"; return 1; fi
  echo "verified $f $3" | cut -c1-110
}
mkdir cdk && cd cdk || exit 1
npm_fetch aws-cdk 2.1151.0 'sha512-4oR/AQfajnFs5x69z/u6qgsimrG9Wv5feqjCqnhIbdojRqJKnAJBW8lqFgV/+7BWfptKlZyByM/3f33Dgy0D0A==' || exit 2
npm_fetch aws-cdk-lib 2.279.0 'sha512-beYzen9rzw7GAtLypYJAC3jEGlH9jLtI0bx/dHt2EP74nZhvd3dJGSsUGSfxYRPzMo1ZngxMQKQEd/7/opUDNg==' || exit 2
npm_fetch constructs 10.8.1 'sha512-98yGXYyhePqPYh3cYu8nzBERmAhC0DONe3UD03okK0nehZ7hYP4wgZuf02a04+uOWxnTJ5Rpp5m0GRNpwyLGGA==' || exit 2
npm init -y >/dev/null 2>&1; npm install --silent --no-audit --no-fund --ignore-scripts ./aws-cdk-2.1151.0.tgz ./aws-cdk-lib-2.279.0.tgz ./constructs-10.8.1.tgz >/dev/null 2>&1
cp "$SRC/programs/cdk/app.js" app.js
echo '## step 15: cdk synth needs no AWS account: the stack names its account and region'
run <<'CMD'
npx --no-install cdk --version
npx --no-install cdk synth --app 'node app.js' -o cdk.out --no-version-reporting --no-notices --quiet; echo "exit=$?"
jq -r '.Resources | to_entries[] | "\(.value.Type)  \(.key)"' cdk.out/artifacts.template.json
CMD
echo '## step 16: what a reviewer reads in the template: the policy grantRead wrote, against the one Terraform wrote'
run <<'CMD'
jq -c '.Resources | to_entries[] | select(.value.Type == "AWS::IAM::Policy") | .value.Properties.PolicyDocument.Statement[] | {Action}' cdk.out/artifacts.template.json
jq -c '.Resources | to_entries[] | select(.value.Type == "AWS::S3::BucketPolicy") | .value.Properties.PolicyDocument.Statement[] | {Effect, Action, Condition}' cdk.out/artifacts.template.json
CMD
check 'cdk synth wrote a template with a bucket and a role' sh -c 'jq -e ".Resources | map(.Type) | index(\"AWS::S3::Bucket\") and index(\"AWS::IAM::Role\")" cdk.out/artifacts.template.json >/dev/null'
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## part 6: node images and host configuration'
# ---------------------------------------------------------------------------
cp -R "$SRC/node-image" node-image && cd node-image || exit 1
echo '## step 17: Packer builds an image from an HCL template (a container image stands in for a machine image)'
run <<'CMD'
packer validate node.pkr.hcl
packer build node.pkr.hcl 2>&1 | grep -E 'Pulling Docker image|Provisioning with|Committing|Tagging image|Imported Docker image: p10|Builds finished' | cut -c1-150
docker run --rm --read-only --cap-drop ALL --user 65534:65534 "p10-09/node-image:0.1.0" sh -c 'cloud-init --version; dpkg-query -W chrony cloud-init-base'
CMD
check 'Packer built the image' sh -c "docker image inspect '$BUILT' >/dev/null 2>&1"

echo '## step 18: cloud-init schema on a good user-data file, then on one with a planted typo (deliberate)'
ci() { docker run --rm -i --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --network none --user 65534:65534 "$BUILT" \
  sh -c 'cat > /tmp/user-data && cloud-init schema --config-file /tmp/user-data; echo "exit=$?"' 2>&1 | grep -v WARNING; }
run <<'CMD'
ci < user-data.yaml
ci < user-data-bad.yaml
CMD
ci_refuses() { ! ci <user-data-bad.yaml | grep -q 'exit=0'; }
check 'cloud-init schema refuses the typo' ci_refuses

echo '## step 19: a one-node kind cluster, to give Ansible a node to configure'
cat >"$work/kind.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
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
              - name: unsafe-no-fsync
                value: "true"
YAML
# Refuse a cluster of this name that already exists: cleanup deletes only a cluster this run made.
kind get clusters 2>/dev/null | grep -qx "$CLUSTER" && { echo "cluster $CLUSTER already exists; delete it or choose another name" >&2; exit 2; }
have_cluster=1
run <<'CMD'
kind create cluster --config "$work/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | grep -E 'Ready|Set kubectl|Thanks'
kubectl config current-context
kubectl get nodes --no-headers | awk '{print $1, $2}'
CMD
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing to go on: the kubectl context does not start with kind-" >&2; exit 2 ;; esac

echo '## step 20: ansible-playbook twice against the node container, over community.docker.docker'
printf '[nodes]\n%s ansible_connection=community.docker.docker ansible_python_interpreter=/usr/bin/python3\n' "$NODE" >inventory.ini
run <<'CMD'
cat inventory.ini
ansible-playbook -i inventory.ini playbook.yml 2>&1 | grep -E '^(PLAY RECAP|TASK|ok:|changed:|skipping:|p10-09)' | sed 's/  *: /: /; s/ *unreachable.*//'
CMD
run <<'CMD'
ansible-playbook -i inventory.ini playbook.yml 2>&1 | grep -E '^(PLAY RECAP|TASK|ok:|changed:|skipping:|p10-09)' | sed 's/  *: /: /; s/ *unreachable.*//'
docker exec p10-09-node-control-plane sysctl net.ipv4.tcp_keepalive_time
CMD
check 'the second ansible run changes nothing' sh -c "ansible-playbook -i inventory.ini playbook.yml 2>&1 | grep -E '^$NODE' | grep -q 'changed=0'"

echo '## step 21: the footprint of this lab on the machine that runs it'
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p10-09-node-control-plane
for e in terraform tofu; do d=repo/modules/cluster; [ $e = tofu ] && d=tofu-cluster; peak_rss $e -chdir="$work/$d" test -no-color; done
free -m 2>/dev/null | head -2
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
du -sh "$work/cache-tf" "$work/cache-tofu" "$work/cdk/node_modules" | sed "s#$work/##"
docker images p10-09/node-image --format 'node image {{.Tag}}: {{.Size}}'
CMD
cd "$work" || exit 1

# ---------------------------------------------------------------------------
echo '## summary'
# ---------------------------------------------------------------------------
echo "elapsed: $((SECONDS / 60)) minutes"
echo "checks failed: $fails"
[ "$fails" = 0 ]
exit $?
