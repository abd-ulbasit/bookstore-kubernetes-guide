# Terraform modules, the alternatives and node images, offline

> A module is an API you publish to yourself and to other teams. This chapter
> shows how to version one, test it without a cloud account, read the
> alternatives to Terraform, and bake and configure the node it runs on.

**Estimated time:** ~45 min read · ~30 min hands-on (the lab is scripted,
about 5 minutes on a runner)

**Prerequisites:** [10.02][r02] for module layout and state ·
[10.07 Part 2][r07-p2] and [Part 3][r07-p3] for tflint and the mock provider ·
[00.07][r00-07] for the local kind cluster

**You'll know after this:**

- lay out a Terraform module with its own examples and tests, and say which
  files a caller depends on
- consume a module by a git tag, and say what a minor tag promises
- write a `terraform test` that refuses an unsafe input without a cloud call,
  and say what the mock hides
- run the same module tests under OpenTofu, and say where the two differ
- read an AWS CDK template and a Pulumi program against the Terraform bucket
  and role
- say what a node image bakes in, validate user-data before first boot, and
  check a playbook for idempotence by running it twice

<!-- tags: terraform, modules, opentofu, packer, ansible, cloud-init, cdk, pulumi, testing, node-images, emulation -->

## Why this exists

Chapter [10.02][r02] covers how to provision a cluster from code, and
[10.07][r07] covers scanning that code. Neither shows you how to publish a
module that other people can use safely, or what runs on the node once the
cluster exists. Three gaps are left. Writing a module that others consume
is one: its interface, its tests per example and what a consumer sees when an
output changes. OpenTofu appears in 10.02 only as a state-encryption note, and
Pulumi and AWS CDK were not covered before this chapter.
The layer under the node, its image, its first boot and its host
configuration, is the third.

This chapter fills those gaps. Every step runs with no cloud account. Terraform
and OpenTofu test the module against mock providers. The AWS emulator runs
locally, and its limits are measured, not assumed. AWS CDK synthesises a
template with no account. The node is a local kind node, configured by Ansible
over the Docker connection. Nothing in the lab calls an AWS API.

The alternatives get the same treatment. A reader who meets Pulumi or CDK at
work needs to know what each one publishes, how its state is kept, and what
the lab could and could not check. The chapter runs what it can and reads the
rest. Where a step only reads a program, the chapter says so.

The module is a copy of the cluster module from the multi-region example in
[14.11](../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md),
changed so that a team other than its author can consume it.

## Mental model

A module is an API. Its inputs are the variables in `variables.tf`. Its
outputs are the values in `outputs.tf`. Its provider contract is the version
pins in `versions.tf`. A caller depends on all three. If you change one in a
way the caller cannot absorb, the caller breaks, whatever version number you
put on the release.

A release is a git tag. A caller selects it with `ref=` in the module source.
Step 5 consumes `v1.0.0` that way, and the consumer's test passes against it.
Step 6 shows the other side: a rename shipped under a minor tag, `v1.1.0`,
fails the consumer's test. The tag number did not protect the caller. The
test did.

A test is a plan on a fake provider. `terraform test` runs the module's own
`tests/module.tftest.hcl` against mock providers, so no cloud call happens. The
mock fills in computed values, and step 4 shows what that buys you: each
example plans, and each unsafe input is refused. The mock has limits, and they
differ between Terraform and OpenTofu. Steps 12 to 13 measure those limits, and
10.07 Part 3 explains the mock itself.

An image bakes what every node needs before the node boots. In the lab that
means packages, cloud-init itself and the time daemon, chrony. Nothing that
differs between hosts goes in the image. Step 17 builds such an image from an
HCL template with Packer. A container image stands in for the machine image,
because the lab has no cloud account to build one from.

cloud-init runs once per instance. It compares the instance ID it cached with
the one it finds at boot. On first boot it runs per-instance configuration.
On later boots it runs only the per-boot steps (the [first-boot
explanation][ci-first]). A typo in user-data shows up at first boot, unless a
schema check catches it before the host reads the file (step 18).

A host is changed by configuration management, not by a new image. A playbook
changes a running host. A second run of the same playbook should change
nothing, and that is the check for idempotence (step 20). Chapter
[14.07][c1407] covers how drift is caught in a pipeline. This chapter covers
the single host.

## Threats and controls

Each threat below belongs to modules, images or the node. The generic IaC
risks are in 10.07. Step numbers refer to the lab's script, which runs them in
order.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A module default exposes a public API endpoint | The module defaults to a private endpoint and refuses `0.0.0.0/0` on a public one (step 4, `public_endpoint_without_cidrs_is_refused` and `open_world_cidr_is_refused`) | [10.04](04-cloud-networking-and-load-balancing.md) for the endpoint itself |
| A breaking output change ships under a minor tag | The consumer's own test pins the tag and reads the outputs it uses. A renamed output fails it (step 6) | [10.02, Version the modules][version-modules] |
| The emulator passes a policy that AWS refuses | Measure the emulator's gaps before you trust its result. moto ignores the `Condition` on a bucket policy (step 10) | [10.07 Part 3][r07-p3] |
| A tool downloaded at install time is not the release you pinned | Each archive is checked against its published SHA-256 before it runs (step 0) | [05.03][c0503] and [18.05][c1805] |
| Terraform state holds a secret in plain text | OpenTofu writes the state encrypted, and Terraform has no such block. The lab checks that the encrypted file holds no plaintext (step 14) | [14.01][c1401] and [10.07 Part 5][r07-p5] |
| A typo in user-data is found only when the host boots | The cloud-init schema refuses an unknown key before the file is used (step 18) | [Part 19][p19] for the node |
| Host configuration drifts from the playbook | The playbook is idempotent, and a second run changes nothing (step 20) | [10.08][r08-talos] for a node OS with no shell to drift |

## Diagrams

Diagram A shows the contract a module publishes and how a consumer selects it.
Diagram B shows the three layers under a running node, and which layer the lab
changed.

### Diagram A: the contract a module publishes

```mermaid
flowchart TB
  subgraph repo["module repository, tagged v1.0.0 then v1.1.0"]
    direction TB
    vars["modules/cluster/variables.tf: inputs"]
    outs["modules/cluster/outputs.tf: outputs"]
    prov["modules/cluster/versions.tf: provider and Terraform pins"]
    ex["modules/cluster/examples/basic and complete"]
    mt["modules/cluster/tests/module.tftest.hcl: plan on mock providers"]
    readme["modules/cluster/README.md: terraform-docs fills it"]
  end
  tag{{"git tag vN.N.N"}}
  subgraph root["consumer root"]
    src["module source: git::URL//modules/cluster?ref=TAG"]
    ct["tests/consumer.tftest.hcl: reads the outputs it uses"]
  end
  vars --> tag
  outs --> tag
  prov --> tag
  ex --> tag
  mt --> tag
  readme --> tag
  tag -->|"ref= selects the tagged commit"| src
  src --> ct
  %% icon: readme none
```

The repository holds the module at `modules/cluster`, with the standard files
and the module's own examples and tests (step 1). A tag marks a commit. The
consumer names that tag with `ref=`, and its own test reads the outputs that
the consumer depends on. The consumer's test is what catches a breaking
change, which the tag alone cannot do (step 6).

### Diagram B: three layers under a running node

```text
Layer 1: the image, built once by Packer (step 17)
  packages, cloud-init and chrony are baked in.
  Nothing that differs between hosts goes in.
        |
        |  a host boots from the image
        v
Layer 2: first boot, cloud-init, once per instance (step 18)
  user-data is checked against the cloud-init schema first.
  First boot runs per-instance configuration.
  Later boots run only the per-boot steps.
        |
        |  the host keeps running
        v
Layer 3: the running host, changed by Ansible when it runs (step 20)
  A playbook changes live state.
  A second run of the same playbook must change nothing.

Which layer the lab ran:
  Layer 1 was built in step 17. Layer 2 was checked in step 18, against the
  schema, and no host booted from it. Steps 19 and 20 ran Ansible against a
  kind node container. That node is Debian 13 with no python3, so the
  playbook installs python3 first. The node is not the Packer image.
```

The lab's changes to a live host ran on layer 3 only. Layers 1 and 2 were
built and checked, but the lab did not boot a host from them. A reader who
wants the full path has to boot the image and run the schema check on the
same file.

## Hands-on: a module others consume, offline

This part turns the cluster module into one another team could consume, and
checks that it stays safe to consume. Nothing here needs a cloud account. You
will read the module's files, run its tests on mock providers, tag a release,
consume the tag from a second root, and then break the module on purpose.
Part 2 adds pre-commit, so the same checks run before each commit.

**Run it with its script.** The blocks below show what
[labs/10-09.sh](../examples/security-lab/labs/10-09.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-09.sh`.
The module is in [the examples tree][module-dir].

### Lab header

- **Tier:** A. Run it only against a machine and a cluster you own: the
  script makes its own cluster and deletes it, and refuses a kubectl context
  that does not start with `kind-`. Parts 1 to 5 need no cluster. Part 6
  makes a one-node kind cluster, `p10-09-node`, from kind
  v0.33.0 and a node image pinned by digest. That cluster keeps the
  PodSecurity admission configuration from [the kind config][kind-config],
  which makes `restricted` the default. Its etcd runs with
  `unsafe-no-fsync`, which only a disposable cluster should use. The
  recording's header says "a kind cluster of 0 nodes". The harness writes
  that for a run with cluster none, which is how Parts 1 to 5 run.
- **Needs:** a local Docker engine, Python 3.13 or newer (ansible-core
  2.22.1), Node.js 22 or newer (aws-cdk 2.1151.0), and `curl`, `unzip`, `tar`,
  `jq`, `git` and `openssl` on the `PATH`. The script exits with status 2 and
  a message when one is missing. A Mac whose system Python is 3.9 needs a newer
  Python first.
- **Versions:** Terraform 1.17.3, OpenTofu 1.13.12, tflint 0.66.0 (the
  terraform ruleset), terraform-docs v0.25.1, pre-commit 4.7.0, Packer 1.16.3
  with the docker plugin 1.1.5, ansible-core 2.22.1 with community.docker
  5.4.2, aws-cdk 2.1151.0 with aws-cdk-lib 2.279.0, moto 5.2.7 by digest, and
  the AWS provider v5.100.0.
- **Where it ran:** a GitHub-hosted runner, [run 50911208380][run-4], on
  Ubuntu 26.04.1 LTS with 4 vCPU and about 16 GiB of memory, as the runner
  reports it. The lab took 5 minutes, ran 14 checks and failed none.
- **Script and transcript:** [`labs/10-09.sh`][labs-script] runs every step.
  Its recorded output is [`evidence/10-09.txt`][evidence]. This part quotes
  steps 0 to 8 of that transcript.
- **Downloads:** each tool, and each Ansible collection tarball, is fetched at
  a pinned release and checked against its published SHA-256 before use, and a
  mismatch stops the script. The Python tools install with `pip
  --require-hashes` from a lock file, `tools/requirements.txt`. The three npm
  packages of Part 5 are checked against their published sha512. Registry
  modules and providers are not hash-pinned by this lab. A real root module
  pins them in its lock file. Apt packages, installed by the Packer build, are
  not hash-pinned either.
- **Memory:** the kind node used 520.5 MiB, moto 82.64 MiB, and the largest
  process of `terraform test` peaked at 337 MiB and of `tofu test` at 295 MiB
  (`peak_rss`, step 21, reads the largest resident set of any process the
  command started). The kind node, moto and one test run, added together, come
  to about 940 MiB, under 1 GiB, as an estimate and not a measured total. The
  runner had 15983 MiB in total (`free -m`, step 21).
- **Disk:** about 745 MB of provider cache for Terraform and 747 MB for
  OpenTofu, since each tool keeps its own. The CDK packages take 230 MB and
  the node image 371 MB.
- **What did not work the first time.** On a Mac, before the first runner
  run, several things failed. Each one is named in the step it affects. Run 1
  ([run 50846327682][run-1]) passed every check, but two `check` lines
  printed nothing, because a redirect on the `check` call hid its own output.
  Run 2 ([run 50847643881][run-2]) printed all 14. Run 3
  ([run 50857443421][run-3]) added the first review's fixes: a check that the
  kind cluster name is free, the `plan -destroy` count in step 11, and
  `inventory.ini` printed in step 20. Run 4, the recording, is Run 3 plus the
  second review's fixes: the script refuses an existing moto container or image
  tag and removes only what it made, and the version print in step 17 runs with
  a read-only root, no capabilities and a non-root user.
- **Remote engines.** The script stops when `DOCKER_HOST` is set or the
  Docker context points at a remote engine. Packer's docker builder does not
  support a remote Docker host either (step 17). Run the lab against a local
  engine.

The lab checks each download, then prints the versions it uses. The checksum
lines come first:

<!-- gate: output -->
```text
verified tf.zip sha256 c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
verified tofu.zip sha256 8b3aaaedb04ee0744419d9af85b19f86f7c2e9573c1624bb6cadd3d7ed4634db
# ...
verified docker-col.tgz sha256 d8aed3c4f2abe9db0d5495baefa4abdf6cba2a62e43119636af06dd819a75700
```

```bash
terraform version | head -1; tofu version | head -1; tflint --version | head -1
terraform-docs --version; packer version; kind version
ansible --version | head -1; pre-commit --version; ansible-galaxy collection list 2>/dev/null | grep community
```

<!-- gate: output -->
```text
Terraform v1.17.3
OpenTofu v1.13.12
TFLint version 0.66.0
terraform-docs version v0.25.1 d73141f linux/amd64
Packer v1.16.3
kind v0.33.0 go1.26.7 linux/amd64
ansible [core 2.22.1]
pre-commit 4.7.0
community.docker                         5.4.2  
community.library_inventory_filtering_v1 1.1.5  
```

### Part 1: the module and its tests

The module is a directory with a fixed set of files. Callers depend on its
inputs, its outputs and its provider pins. The rest is for the author. Part 1
checks the layout, runs the tests, tags a release, and shows what a breaking
change does to a caller.

The commands below assume the layout the script builds in its scratch
directory. `$SRC` stands for the `module-authoring` directory of the
example (`examples/bookstore-platform/terraform/module-authoring`). `repo` is a copy of it, made with `cp -R "$SRC"
repo`, and the commands of Part 1 run from inside `repo`. The scratch
directory also holds `consumer`, `tofu-cluster` and the other directories each
step names. The lines that create them are shown in the step that first needs
them, and [`labs/10-09.sh`][labs-script] has all of them in order.

#### Step 1: the layout and what changed from the multi-region copy

The layout is HashiCorp's [standard module structure][structure], applied to a
module that lives in `modules/cluster` of a repository: the root files, a
README, `examples/` and `tests/`. The page puts examples for submodules in the
repository's root `examples/`. This chapter keeps them inside the module so
`terraform test` can reach them as `./examples/<name>`. List the files:

```bash
find modules/cluster -type f -not -path '*/.terraform/*' | sort
```

<!-- gate: output -->
```text
modules/cluster/.gitignore
modules/cluster/.terraform-docs.yml
modules/cluster/.tflint.hcl
modules/cluster/README.md
modules/cluster/examples/basic/main.tf
modules/cluster/examples/complete/main.tf
modules/cluster/main.tf
modules/cluster/outputs.tf
modules/cluster/tests/module.tftest.hcl
modules/cluster/variables.tf
modules/cluster/versions.tf
```

The structure page says an example should use the source address an outside
caller would use. The two examples here call the module with
`source = "../../"` instead, on purpose, so `terraform test` exercises the
working tree and not a released copy. Step 5 covers the released copy.

The module started as a copy of the cluster module in the multi-region
example. These are the changes that matter to a caller:

- **A typed node group.** `system_node_group` is one object with `optional()`
  attributes, and each default is written in the type. The validation below
  keeps the three sizes in order. It sits inside
  `variable "system_node_group"`:

```hcl
  validation {
    condition     = var.system_node_group.min_size <= var.system_node_group.desired_size && var.system_node_group.desired_size <= var.system_node_group.max_size
    error_message = "system_node_group needs min_size <= desired_size <= max_size."
  }
```

- **A private endpoint by default.** The multi-region copy defaults
  `cluster_endpoint_public_access` to `true`. When this module was copied
  from it, the CIDR list also defaulted to `["0.0.0.0/0"]`, so a caller who
  took the defaults got an API server open to the internet. (The multi-region
  copy has no open default now: it asks the caller for a range.) Here the
  endpoint is private by default, and a caller who turns the public endpoint
  on must also list the CIDRs that may reach it.
  Flipping a default changes what every existing caller gets, so this copy
  starts a new line at `v1.0.0` instead of continuing the old one;
  [10.02][version-modules] says what a tag promises. These two validations sit
  inside `variable "cluster_endpoint_public_access_cidrs"`. The first refuses
  `0.0.0.0/0`. The second reads `cluster_endpoint_public_access`, which makes
  it the cross-variable rule:

```hcl
  validation {
    condition     = alltrue([for c in var.cluster_endpoint_public_access_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "Every entry must be a valid CIDR block, and 0.0.0.0/0 is not accepted."
  }

  validation {
    condition     = !var.cluster_endpoint_public_access || length(var.cluster_endpoint_public_access_cidrs) > 0
    error_message = "cluster_endpoint_public_access = true needs at least one entry in cluster_endpoint_public_access_cidrs."
  }
```

  The first validation blocks the common mistake, not every open range: `::/0`
  and the two half-ranges `0.0.0.0/1` plus `128.0.0.0/1` pass it. A policy
  check on the plan is the control for that, see [10.07][r07].

  Referencing another variable inside a validation block needs Terraform 1.9
  ([Terraform 1.9 changelog][tf-changelog-19]), which is why `versions.tf`
  sets the floor there.

- **Described outputs.** Every output in `outputs.tf` has a `description`.
  Step 6 quotes the one that gets renamed.
- **No provider aliases.** The copy declared `configuration_aliases`. This
  module does not. The caller passes the provider in, and `versions.tf` sets
  only the range. This is `versions.tf` without its comments:

```hcl
terraform {
  required_version = ">= 1.9.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}
```

- **No unused data source.** The copy declared `data "aws_partition"` and
  never read it. On the Mac, tflint reported
  `data "aws_partition" "current" is declared but not used` (that output was
  not kept), and the declaration was removed. Step 2 runs the same linter.
- **The AWS floor.** `main.tf` asks for the EKS module with `~> 20.31`. Its
  newest 20.x release, 20.37.2, needs an AWS provider of `>= 5.95, < 6.0.0`
  per [its versions.tf][eks-versions]. So the module stops at `~> 5.95`,
  below 6.0.0.

#### Step 2: init and tflint

Initialise the module, then lint it:

```bash
terraform -chdir=modules/cluster init -no-color 2>&1 | grep -E 'Installed|Using|Terraform has been' | sed 's/^- //'
tflint --chdir=modules/cluster --format compact; echo "tflint exit=$?"
```

<!-- gate: output -->
```text
Installed hashicorp/cloudinit v2.4.1 (signed by HashiCorp)
Installed hashicorp/null v3.3.2 (signed by HashiCorp)
Installed hashicorp/aws v5.100.0 (signed by HashiCorp)
Installed hashicorp/time v0.14.2 (signed by HashiCorp)
Installed hashicorp/tls v4.4.2 (signed by HashiCorp)
Terraform has been successfully initialized!
tflint exit=0
```

The terraform ruleset ships inside tflint, so nothing is downloaded for it.
The module's `.tflint.hcl` sets the `all` preset:

```hcl
plugin "terraform" {
  enabled = true
  preset  = "all"
}
```

Per the [rule list][tflint-rules], the `recommended` preset enables
`terraform_typed_variables`, `terraform_unused_declarations`,
`terraform_required_providers` and `terraform_required_version`. The `all`
preset adds the rules a module author needs on top:
`terraform_documented_variables`, `terraform_documented_outputs` and
`terraform_standard_module_structure`. The bundled ruleset defaults to
`recommended`, so `.tflint.hcl` sets `preset = "all"` explicitly. The
[ruleset's configuration page][tflint-config] gives `all` as the default only
for the ruleset installed as an external plugin. Leave the line out here and
the three documentation rules do not run. Every input and output of this
module therefore needs a description, which is what a README generated from it
will show. The [10.07 Part 2][r07-p2] section explains tflint plugins and
presets, so this section does not repeat it.

#### Step 3: terraform-docs, and a stale README (deliberate)

`terraform-docs` writes the README's reference tables. In inject mode it
replaces only the text between two markers, so the prose around them stays
hand-written:

```yaml
formatter: "markdown table"
sort:
  enabled: true
  by: required
output:
  file: README.md
  mode: inject
  template: |-
    <!-- BEGIN_TF_DOCS -->
    {{ .Content }}
    <!-- END_TF_DOCS -->
```

The [output documentation][tfdocs-output] covers inject mode. With
`--output-check` the tool writes nothing and exits 1 when the README would
change. The first check runs before the README is regenerated, so it fails.
That is the deliberate part: the README is stale.

```bash
terraform-docs modules/cluster --output-check; echo "exit=$?"
```

<!-- gate: output -->
```text
Error: modules/cluster/README.md is out of date
exit=1
```

Regenerate the README, then check it again. The `grep -c` counts the anchored
rows of the generated tables. That is 21, not the 8 inputs, because outputs,
requirements, providers and modules have rows too (the module declares 8
variables and 8 outputs):

```bash
terraform-docs modules/cluster
```

<!-- gate: output -->
```text
modules/cluster/README.md updated successfully
```

```bash
terraform-docs modules/cluster --output-check; echo "exit=$?"
grep -c '^| <a name' modules/cluster/README.md
grep -A4 '## Inputs' modules/cluster/README.md | cut -c1-150
```

<!-- gate: output -->
```text
modules/cluster/README.md is up to date
exit=0
21
## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_cluster_name"></a> [cluster\_name](#input\_cluster\_name) | Name of the EKS cluster, unique per account and region. Also the prefix o
```

The check exits 0 now. Part 2 runs the same check before each commit, so a
stale README cannot reach the repository.

#### Step 4: one test run per example

The module's tests run on mock providers, so no test can reach AWS. The file
is `tests/module.tftest.hcl`. It opens with the mocks. The `aws` mock supplies
the `mock_data` the module reads, and the other four providers are mocked
with no defaults. The `mock_resource` defaults for the IAM roles, the EKS
cluster and the launch template sit in the same block, and Part 4 explains
why OpenTofu needs them:

```hcl
mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-1a", "us-east-1b", "us-east-1c"] }
  }
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
      arn        = "arn:aws:iam::123456789012:user/mock"
      user_id    = "AIDAMOCK"
    }
  }
  mock_data "aws_partition" {
    defaults = {
      partition          = "aws"
      dns_suffix         = "amazonaws.com"
      reverse_dns_prefix = "com.amazonaws"
    }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  # OpenTofu fills a computed string with random text at plan time, and the
  # provider rejects that as an ARN. Terraform leaves it unknown, so it needs
  # no default; giving one keeps the file working under both.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::123456789012:policy/mock" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:us-east-1:123456789012:cluster/mock"
      endpoint              = "https://mock.gr7.us-east-1.eks.amazonaws.com"
      certificate_authority = [{ data = "bW9jaw==" }]
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-1.amazonaws.com/id/MOCK" }] }]
    }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "null" {}
mock_provider "cloudinit" {}
```

A mock fills in computed attributes only. The
[mocking page][mocking] says a number comes back as 0, a boolean as false and
a string as a random eight-character value. The `mock_data` blocks stand in
for the data sources, so the module plans with no account behind it. The
[10.07 Part 3][r07-p3] section explains the mock in full.

The file has five runs: two examples, a plan of the defaults, and two
refusals. The first run plans the basic example and checks what it names:

```hcl
run "basic_example" {
  command = plan

  module {
    source = "./examples/basic"
  }

  assert {
    condition     = output.cluster_name == "example-basic"
    error_message = "the basic example must name its cluster example-basic"
  }
  # ... the kubeconfig_command assert follows, then the complete example run.
}
```

The safety rule of the module is tested by a run that must fail. This is the
run for the open-world CIDR, with `expect_failures` naming the variable whose
validation has to refuse it:

```hcl
run "open_world_cidr_is_refused" {
  command = plan

  variables {
    cluster_name                         = "interface-test"
    region                               = "us-east-1"
    vpc_cidr                             = "10.50.0.0/16"
    cluster_endpoint_public_access       = true
    cluster_endpoint_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.cluster_endpoint_public_access_cidrs]
}
```

Every run uses `command = plan`, so the test plans and never applies. Run the
file:

```bash
terraform -chdir=modules/cluster test -no-color
```

<!-- gate: output -->
```text
tests/module.tftest.hcl... in progress
  run "basic_example"... pass
  run "complete_example"... pass
  run "defaults_plan"... pass
  run "public_endpoint_without_cidrs_is_refused"... pass
  run "open_world_cidr_is_refused"... pass
tests/module.tftest.hcl... tearing down
tests/module.tftest.hcl... pass

Success! 5 passed, 0 failed.
```

<!-- gate: output -->
```text
check ok: the module tests pass on Terraform 1.17.3
```

A passing run says the module's own logic holds: the inputs are accepted or
refused as written, and the outputs have the values the examples promise. It
does not say that AWS would accept the plan. A mock provider answers no API
call, so nothing in this run evaluates an IAM policy, checks a quota or
validates a subnet against a real VPC. Part 3 returns to what an emulator can
and cannot add.

The two refusal runs use `expect_failures`, which turns a refused input into
a pass. [10.07 Part 3][r07-p3] explains how that works.

Two shakedown failures, on a Mac before the runner recording, shaped this
file. The first mock plan failed three ways. `aws_iam_policy_document`
returned a random string rather than JSON, so the plan failed with `not a JSON
object`. The partition and caller identity produced invalid ARNs. The
availability zones list came back empty, so `slice(..., 0, 3)` failed. Each
now has a `mock_data` default. The second is about an OIDC ARN. A computed ARN
is unknown at plan time, so the first assertion on it failed with `Unknown
condition value`. `override_during = plan` fixed that on Terraform, but
OpenTofu refuses the argument. So the tests assert only outputs that are known
at plan time. The output of these Mac failures was not kept, so the runner
recording does not show them.

#### Step 5: tag it and consume the tag

Commit the module and tag the commit `v1.0.0` in a local repository. The lab
makes the repository with `git init` in its copy of the example, and sets a
throwaway author so that the commit works on a machine with no git identity:

```bash
git init -q -b main
git config user.email lab@example.invalid
git config user.name lab
git add -A && git commit -qm 'cluster module v1.0.0' && git tag v1.0.0
```

The consumer is a separate root that names the module by its tag. The lab's
repository is a local directory, so the source uses `git::file://`. Your own
consumer names a git host, as [10.02][r02] shows.

The consumer root has the same provider range as the module, configures the
AWS provider, passes three inputs and re-exports the two outputs it depends
on. `<scratch>` stands for the lab's scratch directory. This is the whole
`main.tf`:

```hcl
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
  source = "git::file://<scratch>/repo//modules/cluster?ref=v1.0.0"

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
```

Its test, `tests/consumer.tftest.hcl`, keeps its own copy of the mock
providers, because they are the root's fixture and not the module's. The lab
does not retype them. It copies the five `mock_provider` blocks, from `aws`
through `cloudinit`, out of the module's test file (step 4 shows that file),
and appends one run with `cat`. The copy is this command:

```bash
sed -n '/^mock_provider "aws"/,/^mock_provider "cloudinit"/p' \
  "$work/repo/modules/cluster/tests/module.tftest.hcl" >tests/consumer.tftest.hcl
```

The run that follows the copied blocks reads the outputs the root uses:

```hcl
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
```

Check the source line:

```bash
grep -n 'ref=' main.tf
```

<!-- gate: output -->
```text
16:  source = "git::file:///tmp/tmp.p2h2RMbT5t/repo//modules/cluster?ref=v1.0.0"
```

`//modules/cluster` selects the directory in the repository, and `?ref=`
selects the tag. The `//` form and `git::file://` are not explained on the
[module sources page][tfsources], so the lab measured both. The path is the
lab's scratch directory. Without `?ref=`, the source follows the default
branch, so the module can change under the consumer. The
[version-the-modules section][version-modules] of 10.02 covers `?ref=` and the
floating-ref hazard, and the sources page lists the values `ref` accepts.

Initialise the consumer and run its own test:

```bash
terraform init -no-color 2>&1 | grep -E 'Downloading git|Terraform has been'
terraform test -no-color
```

<!-- gate: output -->
```text
Downloading git::file:///tmp/tmp.p2h2RMbT5t/repo?ref=v1.0.0 for cluster...
Terraform has been successfully initialized!
tests/consumer.tftest.hcl... in progress
  run "reads_the_outputs_it_depends_on"... pass
tests/consumer.tftest.hcl... tearing down
tests/consumer.tftest.hcl... pass

Success! 1 passed, 0 failed.
```

<!-- gate: output -->
```text
check ok: the consumer test passes against v1.0.0
```

The consumer's test reads the outputs it depends on. That is the contract
between the two roots, and the test is the check on it.

#### Step 6: a breaking change, caught twice (deliberate)

This step is deliberate. The author renames the `kubeconfig_command` output to
`kubeconfig` and tags the result `v1.1.0`, a minor release. Before the change,
the block in `outputs.tf` reads:

```hcl
output "kubeconfig_command" {
  description = "The aws CLI command that writes this cluster's kubeconfig entry."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}
```

The change is one line: the block's name. One `sed` makes it, from `repo`:

```bash
sed -i 's/^output "kubeconfig_command"/output "kubeconfig"/' modules/cluster/outputs.tf
```

(On macOS, `sed -i` wants a suffix argument, such as `-i.bak`.) Git counts the
change as one line added and one removed:

```bash
git diff --stat | tail -1
```

<!-- gate: output -->
```text
 1 file changed, 1 insertion(+), 1 deletion(-)
```

The module's own tests run first. They fail, because the basic example reads
the old name:

```bash
terraform -chdir=modules/cluster test -no-color 2>&1 | grep -E 'Error|Unsupported|fail|Failure' | sort | uniq -c
```

<!-- gate: output -->
```text
      1   run "basic_example"... fail
      1 Error: Unsupported attribute
      1 Failure! 0 passed, 1 failed, 4 skipped.
      1 tests/module.tftest.hcl... fail
```

<!-- gate: output -->
```text
check ok: the module's own tests catch the rename
```

The author commits the rename and tags it `v1.1.0`. The consumer then takes
the minor tag, with one more `sed` on its `ref=`, and its test fails too:

```bash
git commit -qam 'rename output kubeconfig_command to kubeconfig' && git tag v1.1.0
cd ../consumer
sed -i 's/?ref=v1.0.0/?ref=v1.1.0/' main.tf
```

```bash
grep -n 'ref=' main.tf
terraform init -upgrade -no-color 2>&1 | grep -E 'Downloading git|Terraform has been'
terraform test -no-color 2>&1 | grep -E 'Error|Unsupported|does not have|fail|Failure' | sort | uniq -c
```

<!-- gate: output -->
```text
16:  source = "git::file:///tmp/tmp.p2h2RMbT5t/repo//modules/cluster?ref=v1.1.0"
Downloading git::file:///tmp/tmp.p2h2RMbT5t/repo?ref=v1.1.0 for cluster...
Terraform has been successfully initialized!
      1   run "reads_the_outputs_it_depends_on"... fail
      1 Error: Unsupported attribute
      1 Failure! 0 passed, 1 failed.
      1 This object does not have an attribute named "kubeconfig_command".
      1 tests/consumer.tftest.hcl... fail
```

<!-- gate: output -->
```text
check ok: the consumer's test catches the tag it should not take
```

Two tests caught one rename. The tag was the part that got it wrong. Under
semantic versioning, removing or renaming a public output is a breaking
change, so it needs a major bump. A minor tag tells every consumer the upgrade
is safe. For this change, publish `v2.0.0`, or keep the old name and add the
new one beside it. The consumer's pin on `ref=v1.0.0` is what kept the
consumer safe until it chose to take the new tag; a floating `ref` would have
taken the change without a decision.

> **Sidebar: Terratest.** [Terratest][terratest] is a Go library. Its tests
> "deploy real resources into real environments" and must clean up after
> themselves. It answers a different question from this part. It checks a
> module against a real account, at real cost. The tests here need no
> account and still catch the rename. Reach for Terratest when a plan cannot
> show what you need to know.

### Part 2: pre-commit

Part 2 runs the four checks that belong before each commit: `terraform fmt`,
`terraform validate`, tflint and the README check from Part 1. The
[pre-commit][precommit] tool reads `.pre-commit-config.yaml`. Each hook is a
`repo: local` entry, which runs a tool already on your PATH, so pre-commit
clones nothing. The `fmt` hook looks like this, and the other three follow the
same shape:

```yaml
repos:
  - repo: local
    hooks:
      - id: terraform-fmt
        name: terraform fmt
        entry: terraform fmt -check -diff -recursive modules
        language: unsupported
        pass_filenames: false
        files: \.(tf|tftest\.hcl)$
```

`pre-commit install` would wire the hooks into `git commit`. The lab does
not install them. It runs them with `pre-commit run`, which is the same set of
checks without the commit. `language: unsupported` runs the `entry` command as
it is. On the Mac,
pre-commit warned that `language: system` is the old name of this setting,
and that the alias will be removed (not captured in a kept log). The hooks
therefore use `unsupported`.

The usual alternative is the community
[antonbabenko/pre-commit-terraform][apt-repo] repository. It wraps the same
tools and pins each hook to a revision. The lab does not run it.

#### Step 7: four hooks pass

```bash
pre-commit run --all-files
```

<!-- gate: output -->
```text
terraform fmt............................................................Passed
terraform validate.......................................................Passed
tflint...................................................................Passed
terraform-docs (fails if README is stale)................................Passed
```

<!-- gate: output -->
```text
check ok: pre-commit passes on v1.0.0
```

`--all-files` runs every hook on every file, which is the right setting for a
first run on a module.

#### Step 8: an unformatted file stops the commit (deliberate)

This step is deliberate. The lab pads the `=` in `required_version` in
`versions.tf`, so the file no longer matches `terraform fmt`. The grep keeps
the hook results and the diff lines from `fmt`:

```bash
pre-commit run --all-files 2>&1 | grep -E 'Passed|Failed|^[+-] +required_version'
```

<!-- gate: output -->
```text
terraform fmt............................................................Failed
-  required_version   = ">= 1.9.0, < 2.0.0"
+  required_version = ">= 1.9.0, < 2.0.0"
terraform validate.......................................................Passed
tflint...................................................................Passed
terraform-docs (fails if README is stale)................................Passed
```

<!-- gate: output -->
```text
check ok: pre-commit refuses an unformatted file
```

The `-` line is the padded file and the `+` line is what `terraform fmt`
wants. Only the formatting hook fails. The other three still pass, which shows
that each hook checks one thing. Once installed, a failed hook stops the
commit, so the padding never reaches the repository. The fix is to let
`terraform fmt` rewrite the file, then run the hooks again.

### Part 3: an apply against an emulator (emulation, not AWS)

Part 3 is emulation. Nothing in it calls AWS. A small configuration, in the
`emulator/` directory of the example tree, is applied to moto, a fake AWS API
that runs in one container on your own machine. The configuration is not the
cluster module: it is the bucket and the role that Part 5 writes again in
AWS CDK and Pulumi. A clean apply and destroy show that the configuration can
create and remove its resources through an API that answers like S3 and IAM.
They do not show that it is secure. Step 10 shows where the emulator's
answers part from AWS's.

moto runs in server mode. The [moto server mode page][moto-server] starts
the server in a container and asks you to point the SDK at it with
`endpoint_url`. The lab runs the image pinned by digest, with these
settings:

- the image is `motoserver/moto:5.2.7`, pinned by the digest of its
  image index:
  `sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219`
- a read-only root filesystem (`--read-only`, with a tmpfs on `/tmp`)
- all Linux capabilities dropped (`--cap-drop ALL`)
- `no-new-privileges`, a non-root user (`--user 65534:65534`) and a limit of
  256 processes
- a memory limit of 512 MiB
- the port published on the loopback interface only
  (`-p 127.0.0.1:PORT:5000`), so the emulator is not reachable from other
  machines

The Terraform provider in `emulator/main.tf` sends its S3, IAM, KMS and STS calls
to that endpoint. It uses fake access keys, sets `s3_use_path_style`, and
turns off the provider's checks that would otherwise reach real AWS
services. Only the provider block differs from what a real account needs. The
file holds eight managed resources, and it is short enough to read in full:

```hcl
terraform {
  required_version = ">= 1.9.0, < 2.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95"
    }
  }
}

# Every service endpoint points at the moto container. The keys are fake and
# the three skip flags stop the provider asking AWS who it is.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true

  endpoints {
    s3  = var.endpoint
    iam = var.endpoint
    kms = var.endpoint
    sts = var.endpoint
  }
}

resource "aws_s3_bucket" "artifacts" {
  bucket = "p10-09-artifacts"
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  versioning_configuration {
    status = "Enabled"
  }
}

# A customer-managed key for the bucket's default encryption. Moto stores the
# setting and does not encrypt anything.
resource "aws_kms_key" "artifacts" {
  description             = "Default encryption key for the p10-09 artifacts bucket"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.artifacts.arn
    }
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "read" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/*"]
  }
}

resource "aws_iam_role" "reader" {
  name               = "p10-09-artifact-reader"
  assume_role_policy = data.aws_iam_policy_document.trust.json
}

resource "aws_iam_role_policy" "read" {
  name   = "read-artifacts"
  role   = aws_iam_role.reader.id
  policy = data.aws_iam_policy_document.read.json
}

# Denies every request that is not over TLS. Moto stores it and ignores it.
data "aws_iam_policy_document" "tls_only" {
  statement {
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.artifacts.arn, "${aws_s3_bucket.artifacts.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "tls_only" {
  bucket     = aws_s3_bucket.artifacts.id
  policy     = data.aws_iam_policy_document.tls_only.json
  depends_on = [aws_s3_bucket_public_access_block.artifacts]
}

variable "endpoint" {
  description = "URL of the moto server that stands in for AWS."
  type        = string
  default     = "http://127.0.0.1:5055"
}
```

The `endpoint` default, port 5055, is the port the lab publishes. The three
data sources are not managed resources, so the state holds eight.

The KMS key and the default encryption are there for the repository's own
scan. Trivy's misconfiguration check AWS-0132 flags a bucket that does not
encrypt with a customer-managed key, and the repository's pull-request scan
refuses a new high finding. With the key in place, `trivy config` on this
directory still reports AWS-0089 (access logging is off, severity low). The
file does not address that one.

#### Step 9: apply to moto

The lab starts the container with the settings above. The command it runs,
with the digest from the first bullet, is:

```bash
# motoserver/moto:5.2.7, by the digest of its image index
docker run -d --name p10-09-moto --read-only --tmpfs /tmp --cap-drop ALL \
  --security-opt no-new-privileges --memory 512m --pids-limit 256 \
  --user 65534:65534 -p 127.0.0.1:5055:5000 \
  motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219
```

Run the apply from the emulator directory. The `grep` filters keep only the
lines that matter.

```bash
terraform init -no-color 2>&1 | grep -E 'Terraform has been'
terraform apply -auto-approve -no-color 2>&1 | grep -E 'Creation complete|Apply complete'
terraform state list | grep -v '^data\.'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p10-09-moto
```

<!-- gate: output -->
```text
Terraform has been successfully initialized!
aws_iam_role.reader: Creation complete after 1s [id=p10-09-artifact-reader]
aws_s3_bucket.artifacts: Creation complete after 1s [id=p10-09-artifacts]
aws_s3_bucket_public_access_block.artifacts: Creation complete after 0s [id=p10-09-artifacts]
aws_iam_role_policy.read: Creation complete after 0s [id=p10-09-artifact-reader:read-artifacts]
aws_s3_bucket_policy.tls_only: Creation complete after 0s [id=p10-09-artifacts]
aws_s3_bucket_versioning.artifacts: Creation complete after 2s [id=p10-09-artifacts]
aws_kms_key.artifacts: Creation complete after 5s [id=40d8ae30-df66-46b2-94b8-61a5f4f47cb7]
aws_s3_bucket_server_side_encryption_configuration.artifacts: Creation complete after 0s [id=p10-09-artifacts]
Apply complete! Resources: 8 added, 0 changed, 0 destroyed.
aws_iam_role.reader
aws_iam_role_policy.read
aws_kms_key.artifacts
aws_s3_bucket.artifacts
aws_s3_bucket_policy.tls_only
aws_s3_bucket_public_access_block.artifacts
aws_s3_bucket_server_side_encryption_configuration.artifacts
aws_s3_bucket_versioning.artifacts
p10-09-moto 82.64MiB / 512MiB
```

This output is from emulation, not AWS. The eight resources exist only in
moto. The ids, such as `p10-09-artifacts`, are names the lab chose, not
AWS account identifiers. The container used 82.64 MiB of its 512 MiB limit
at this point.

The apply created the resources, and the state lists them. That is all this
step proves. The emulator did not check that the role's policy is
least-privilege, that the bucket is reachable by the role, or that the
bucket policy means what it says. Step 10 probes the last of these.

#### Step 10: what the emulator gets wrong (deliberate probe)

This step is deliberate. It sends the same request three ways, and the
answers do not all match AWS. The probe sends a plain-HTTP `PutObject`
(no TLS) to the bucket in three states: with no bucket policy, with a
policy that denies when the request is not over TLS, and with a policy
that denies when it is over TLS.

AWS checks the `aws:SecureTransport` condition key on each request. The
[S3 example bucket policies][s3-examples] show a Deny for requests where
that key is `false`, which restricts a bucket to HTTPS. A plain-HTTP request
has `aws:SecureTransport` set to `false`, so the first Deny applies to it.
A Deny that applies when the key is `true` does not match a plain-HTTP
request, so AWS allows it.

The probe is a short boto3 script. The lab writes it to `$work/probe.py` and
runs it inside the moto container:

```python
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
```

```bash
docker exec -i p10-09-moto python - < "$work/probe.py"
```

<!-- gate: output -->
```text
no policy, plain http:                               200
deny when not TLS, plain http (AWS: denied):         403
deny when TLS, plain http (AWS: no deny applies):    403
```

Two of the three lines match AWS. The third does not. With no policy, the
request succeeds, as it should. With the deny-when-not-TLS policy, moto
returns 403, which matches AWS. With the deny-when-TLS policy, moto also
returns 403, but AWS would allow the request.

The cause is that moto 5.2.7 stores a bucket policy and enforces its Deny,
but it ignores the policy's `Condition`. The Deny applies to every request,
whatever the condition says. In moto's source (5.2.7, `get_permission` in
`moto/s3/models.py` and `_check_conditions` in `moto/iam/access_control.py`)
the bucket policy is evaluated with no request context, so every condition is
treated as met. For a Deny statement moto over-denies, as measured: a bucket
that AWS would let accept plain HTTP refuses it in moto, and a test run against
the emulator would fail where the real bucket would pass. Because moto treats
a `Condition` as met whatever the request, an `Allow` that carries a
`Condition` would over-allow, the opposite direction. Only the Deny case was
run here.

The emulator also does not check who is calling. The
[moto IAM page][moto-iam] says that by default moto does not enforce IAM,
and that with no `INITIAL_NO_AUTH_ACTION_COUNT` it will "never perform any
authentication at all". It describes its IAM implementation as "very
basic". So the fake keys in the provider are never checked, and no
policy on the caller's side is tested.

This lab did not test, and does not claim to test, these things:

- condition evaluation beyond the single `aws:SecureTransport` case above
- service control policies
- service quotas
- consistency: how long a change takes to show up in other calls
- global bucket-name uniqueness, which is enforced across all AWS accounts

The emulator answers one question: does the module apply and destroy. It
does not answer whether the result is secure. A passing run here is a
check on the module's wiring. The security claims in this chapter are
checked against AWS's documentation and, where the lab can, against
captured output from the emulator, with the difference stated.

#### Step 11: destroy

Count the resources in state, plan the destroy, destroy the stack and check
that the emulator holds no buckets.

```bash
terraform state list | grep -vc '^data\.'
terraform plan -destroy -no-color 2>&1 | grep -E 'has been deleted|^Plan:'
terraform destroy -auto-approve -no-color 2>&1 | grep -E 'Destroy complete'
terraform state list | wc -l
docker exec p10-09-moto python -c "import boto3; print('buckets left:', len(boto3.client('s3', endpoint_url='http://localhost:5000', aws_access_key_id='test', aws_secret_access_key='test', region_name='us-east-1').list_buckets()['Buckets']))"
```

<!-- gate: output -->
```text
8
Plan: 0 to add, 0 to change, 7 to destroy.
Destroy complete! Resources: 7 destroyed.
0
buckets left: 0
```

The state is empty, and the emulator lists no buckets. State held eight
resources and the destroy plan counted seven. The probe in step 10 removed the
bucket policy through the emulator's API, outside Terraform, so the refresh
that a destroy plan runs found `aws_s3_bucket_policy.tls_only` gone and
dropped it from state before planning. The probe had to remove it, because on
a Mac an earlier destroy failed (that output was not kept): the versioned
bucket still held the object the probe wrote, and the Deny policy stood on it.
The second `grep` pattern, `has been deleted`, matched nothing, so the plan
output does not name the resource, and the two counts, 8 and 7, are the
evidence. The line to check is `buckets left: 0`, which is the state of the
emulator after the run.

### Part 4: OpenTofu

OpenTofu is an open-source alternative to Terraform, licensed under MPL 2.0.
Part 4 runs the same module tests on OpenTofu 1.13.12, released 2026-12-17
([release page][tofu-release]). The divergence list at the end of this part
gives the differences this chapter measured.

The module's own test file goes to `tofu test` unchanged, because OpenTofu
reads the same `.tftest.hcl` format. Mock providers were added to OpenTofu in
1.8.0. The tests use mock providers, as chapter [10.07][r07] explains for
Terraform.

#### Step 12: the same module tests under tofu test

OpenTofu gets its own copy of the module, taken from the example tree and not
from `repo`. Terraform's `.terraform` directory and lock file are in `repo`,
and the two tools keep separate provider caches. From the scratch directory:

```bash
cp -R "$SRC/modules/cluster" tofu-cluster
tofu -chdir=tofu-cluster init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu -chdir=tofu-cluster test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|^tests'
```

<!-- gate: output -->
```text
OpenTofu has been successfully initialized!
tests/module.tftest.hcl... pass
  run "basic_example"... pass
  run "complete_example"... pass
  run "defaults_plan"... pass
  run "public_endpoint_without_cidrs_is_refused"... pass
  run "open_world_cidr_is_refused"... pass
Success! 5 passed, 0 failed.
```

All five runs pass on OpenTofu 1.13.12. The module's tests are the same
file that Terraform runs, and the module is unchanged. The defaults that
make the tests pass on OpenTofu are in this file, and step 12b shows what
happens without them.

#### Step 12b: the same file without the mock_resource defaults (deliberate)

This step is deliberate. The test file in `tofu-cluster` has four
`mock_resource` default blocks. They cover `aws_iam_role`,
`aws_iam_policy`, `aws_eks_cluster` and `aws_launch_template`. The
`terraform-bare` and `tofu-bare` copies remove those four defaults and
nothing else, and the lab runs the same five runs on each. The lab builds the
two directories with one `sed` that deletes each `mock_resource` block of the
module's test file, from its opening line to its closing `  }`, and writes the
result over the copy's test file:

```bash
mkdir tofu-bare terraform-bare && cp -R tofu-cluster/. tofu-bare/ && cp -R repo/modules/cluster/. terraform-bare/
for d in tofu-bare terraform-bare; do sed '/^  mock_resource /,/^  }$/d' "$SRC/modules/cluster/tests/module.tftest.hcl" >"$d/tests/module.tftest.hcl"; done
```

`$SRC` is the module's source directory in the examples tree. Then run each
tool:

```bash
terraform -chdir=terraform-bare test -no-color 2>&1 | grep -E '^Success|^Failure'
tofu -chdir=tofu-bare test -no-color 2>&1 | grep -E 'invalid ARN|^Failure|^Success' | sed -E 's/\([A-Za-z0-9]+\)/(random)/' | sort | uniq -c
```

<!-- gate: output -->
```text
Success! 5 passed, 0 failed.
      2 Error: "policy_arn" (random) is an invalid ARN: arn: invalid prefix
      1 Error: "role_arn" (random) is an invalid ARN: arn: invalid prefix
      1 Failure! 0 passed, 1 failed, 4 skipped.
```

Terraform passes all five runs without the defaults. OpenTofu fails one run
with three "invalid ARN" errors, and skips the four runs after it. The
`sed` in the second command replaces the random text in each error with
`(random)`, so that the three errors group together. The text differs on
each run.

The difference is in how a mock fills computed attributes. Terraform's
[mocking page][mocking] says a mock provider generates values only for
computed attributes, and that at plan they show as "(known after apply)".
In this run Terraform left the ARNs unknown at plan, so the module's plan
passed without a default. OpenTofu generated a random string at plan
time instead. The AWS provider rejects a random string as an ARN, so the
plan fails.

Removing all four makes the first run fail on the role and policy ARNs. The
EKS cluster and launch template defaults were not tested one by one, so the
lab shows that the set is needed, not that each of the four is. They are a fix
in the test, not in the module. A test that needs them is also a
reminder that the mock is not a real provider. Keep the defaults, and keep
the note that says why they are there.

#### Step 13: a syntax Terraform accepts and OpenTofu refuses (deliberate)

This step is deliberate. An `override_resource` block inside a `run` can take
`override_during`, which sets whether an override applies during the plan or
the apply. Terraform
added the argument in 1.11.0, released 2025-02-27
([Terraform 1.11 changelog][tf-changelog-111]). The `diverge`
directory holds the whole experiment: one resource, and one test file with a
single `override_resource` block. The lab writes both files with `cat`.
`diverge/main.tf`:

```hcl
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
```

`diverge/diverge.tftest.hcl`:

```hcl
mock_provider "aws" {}

run "override_during_plan" {
  command = plan

  override_resource {
    target          = aws_s3_bucket.example
    override_during = plan
    values          = { arn = "arn:aws:s3:::example" }
  }
}
```

The same file goes to both tools.

```bash
terraform -chdir=diverge init -no-color 2>&1 | grep -E 'Terraform has been'
terraform -chdir=diverge test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|Unsupported|not expected'
tofu -chdir=diverge init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu -chdir=diverge test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|Unsupported|not expected'
```

<!-- gate: output -->
```text
Terraform has been successfully initialized!
  run "override_during_plan"... pass
Success! 1 passed, 0 failed.
Error: Unsupported argument
An argument named "override_during" is not expected here.
```

Terraform runs the test and passes it. OpenTofu 1.13.12 refuses the file
at parse time with `An argument named "override_during" is not expected
here.` The `OpenTofu has been successfully initialized!` line, which the
`tofu init` filter would print, is also absent from the output. A test written
for Terraform 1.11 or later is therefore not portable to OpenTofu. The fix is
to remove the argument on the OpenTofu side, or to keep two test files. This
chapter's tests do not use `override_during` for that reason: they assert only
on outputs that are known at plan time.

#### Step 14: state encryption

OpenTofu 1.13.12 can encrypt its state file. State encryption arrived in
OpenTofu 1.7.0: the [1.7 changelog][tofu-changelog-17] announces "optional
end-to-end encryption for state files". Chapter [10.02][r02] notes that the
OpenTofu docs do not name the release that added it. The version here comes
from the changelog. The lab encrypts state only; plan encryption, which the
docs also describe, was not run.

The configuration is an `encryption` block with a key provider, a method
and a state block that names them. The key provider here is `pbkdf2`, which
derives a key from a passphrase, and the method is `aes_gcm`. The
[OpenTofu encryption docs][tofu-encryption] give the block syntax. The
`TF_ENCRYPTION` environment variable sets the same configuration from the
environment, and it overrides the configuration in code. The lab's file is
`opentofu/main.tf`. The passphrase comes in as a sensitive variable, which the
script sets from the environment (`TF_VAR_state_passphrase`) to a throwaway
string and unsets afterwards. The lab runs it in a copy of the `opentofu/`
directory of the example:

```bash
cp -R "$SRC/opentofu" enc && cd enc
export TF_VAR_state_passphrase='lab-only-passphrase-0123456789'
```

The file is:

```hcl
terraform {
  encryption {
    key_provider "pbkdf2" "lab" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "lab" {
      keys = key_provider.pbkdf2.lab
    }
    state {
      method   = method.aes_gcm.lab
      enforced = true
    }
  }
}

variable "state_passphrase" {
  type      = string
  sensitive = true
}

resource "terraform_data" "note" {
  input = "bookstore-secret-value"
}
```

Apply it, then look at the state file and try Terraform on the same
directory:

```bash
tofu init -no-color 2>&1 | grep -E 'OpenTofu has been'
tofu apply -auto-approve -no-color 2>&1 | grep -E 'Apply complete'
jq -r 'keys | join(" ")' terraform.tfstate
echo "plaintext hits in the state file: $(grep -c bookstore-secret-value terraform.tfstate)"
tofu state list
terraform validate -no-color 2>&1 | grep -E 'Error|Unsupported block' | head -2
```

<!-- gate: output -->
```text
OpenTofu has been successfully initialized!
Apply complete! Resources: 1 added, 0 changed, 0 destroyed.
encrypted_data encryption_version lineage meta serial
plaintext hits in the state file: 0
terraform_data.note
Error: Unsupported block type
```

The state file's top-level keys are `encrypted_data`, `encryption_version`,
`lineage`, `meta` and `serial`. The resource's values are inside
`encrypted_data`. The secret string the lab put in the resource appears
zero times in the file. That check looks for one string only. It shows the
secret is not stored in clear text. It does not prove that nothing else in
the file is readable, so the state's keys are the other half of the check.

`tofu state list` still works, because OpenTofu has the key. Terraform
cannot read the configuration at all. `terraform validate` stops at the
encryption block with "Unsupported block type", so a team that moves to
OpenTofu for this state cannot go back to Terraform without removing the
block.

This encryption protects the state at rest. It does not protect it from
whoever runs `tofu`. The passphrase is in the configuration or in
`TF_ENCRYPTION`, so anyone who can run `tofu` with that configuration can
read the state, and chapter [10.02][r02] says the same. The lab's passphrase
is a throwaway string, because the state is disposable. For where state lives in
production, see chapter [14.01][c1401], and see [10.07 Part 5][r07-p5] for
keeping a secret out of state in the first place.

#### Where the two have diverged

As of 2026-12-21. Each line is sourced, and each one is a difference this
chapter measured or read from the source named.

- **Licence.** Terraform 1.6.0 and later are under the Business Source
  License 1.1 (BUSL 1.1). The licensor is International Business Machines
  Corporation (IBM). The Additional Use Grant allows production use, except
  for offering the work to third parties on a hosted or embedded basis in
  competition with IBM's paid versions
  ([Terraform 1.17.3 LICENSE][tf-license]). IBM completed its acquisition
  of HashiCorp on 2025-02-27
  ([IBM newsroom][ibm-acquisition]). OpenTofu is under MPL 2.0
  ([OpenTofu LICENSE][tofu-license]).
- **State encryption.** OpenTofu 1.7.0 added it
  ([OpenTofu 1.7 changelog][tofu-changelog-17]). Terraform 1.17.3 has no
  encryption block: step 14 shows `terraform validate` refusing it.
- **Mock providers.** Terraform added `terraform test` mocking in 1.7.0
  ([Terraform mocking][mocking]). OpenTofu added `mock_provider`,
  `mock_resource` and `mock_data` in 1.8.0
  ([OpenTofu 1.8 changelog][tofu-changelog-18]).
- **Computed defaults at plan.** Terraform leaves a computed ARN unknown at
  plan. OpenTofu generates a random string, and the AWS provider rejects it.
  Step 12b measured this: three "invalid ARN" errors without the defaults,
  and Terraform passes.
- **override_during.** Terraform 1.11.0 added it, released 2025-02-27
  ([Terraform 1.11 changelog][tf-changelog-111]). OpenTofu 1.13.12 refuses
  the argument at parse time. Step 13 measured this. The `source` argument of
  `mock_provider`, which points at `.tfmock.hcl` files in the [Terraform
  docs][mocking], was refused the same way by OpenTofu in the first shakedown
  on a Mac. The recording does not show it, so treat that line as unverified
  here.
- **Release lines.** The Terraform version this lab uses is 1.17.3, from the
  HashiCorp release archive
  ([Terraform 1.17.3 release][tf-release]). OpenTofu has two current lines:
  1.13.12 and 1.12.14, both released 2026-12-17
  ([OpenTofu 1.13.12 release][tofu-release]).

Write-only attributes, which Terraform 1.11 added, are run in chapter
[10.07][r07-p5], Part 5. The state handling in step 14 is a small version of
the production question in chapter [14.01][c1401].

### Part 5: the same bucket and role in AWS CDK and Pulumi

The Terraform module applied a bucket, its versioning, a KMS key with the
bucket's default encryption, a public access block, a role, an inline policy and a bucket policy (step 9). This part writes the
bucket and role in AWS CDK and in Pulumi. The CDK program also writes the
TLS-only bucket policy and runs with no AWS account. The Pulumi program leaves
that policy out. The Pulumi program is read and reviewed here, not run.

The lab checked each package tarball against its published sha512 before it
installed the package. These are the three lines the run printed, with the
hash cut short by the script:

<!-- gate: output -->
```text
verified aws-cdk-2.1151.0.tgz sha512-4oR/AQfajnFs5x69z/u6qgsimrG9Wv5feqjCqnhIbdojRqJKnAJBW8lqFgV/+7BWfptKlZyBy
verified aws-cdk-lib-2.279.0.tgz sha512-beYzen9rzw7GAtLypYJAC3jEGlH9jLtI0bx/dHt2EP74nZhvd3dJGSsUGSfxYRPzMo1Zng
verified constructs-10.8.1.tgz sha512-98yGXYyhePqPYh3cYu8nzBERmAhC0DONe3UD03okK0nehZ7hYP4wgZuf02a04+uOWxnTJ5Rp
```

Check each tarball against its published hash before you install it, and keep
the versions you checked.

The CLI and the construct library have separate version lines. Since early
2025 the CLI is numbered on its own, so `aws-cdk` 2.1151.0 is the CLI and
`aws-cdk-lib` 2.279.0 is the library the program imports. The
[AWS announcement of the split][cdk-split] and the
[versioning guide][cdk-versioning] explain the two lines. The CLI 2.1151.0
needs Node.js 22 or later, as the [npm metadata][npm-cdk] records.

#### Step 15: cdk synth with no account

The lab works in a directory `cdk`. It has already fetched the three tarballs
with `npm pack` and checked them (above). It installs them from the files, with
install scripts off, and copies the program in:

```bash
mkdir cdk && cd cdk
npm init -y >/dev/null
npm install --ignore-scripts ./aws-cdk-2.1151.0.tgz ./aws-cdk-lib-2.279.0.tgz ./constructs-10.8.1.tgz
cp "$SRC/programs/cdk/app.js" app.js
```

This is the whole CDK program. It is 27 lines and has one stack.

```js
// The same bucket and role as emulator/main.tf, in AWS CDK (JavaScript).
// `cdk synth` turns it into a CloudFormation template without touching AWS:
// the account and region are fixed here, so no credentials are looked up.
const { App, Stack } = require('aws-cdk-lib');
const s3 = require('aws-cdk-lib/aws-s3');
const iam = require('aws-cdk-lib/aws-iam');

class ArtifactsStack extends Stack {
  constructor(scope, id, props) {
    super(scope, id, props);
    const bucket = new s3.Bucket(this, 'Artifacts', {
      bucketName: 'p10-09-artifacts',
      versioned: true,
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      enforceSSL: true,
    });
    const role = new iam.Role(this, 'Reader', {
      roleName: 'p10-09-artifact-reader',
      assumedBy: new iam.ServicePrincipal('ec2.amazonaws.com'),
    });
    bucket.grantRead(role);
  }
}

new ArtifactsStack(new App(), 'artifacts', {
  env: { account: '123456789012', region: 'us-east-1' },
});
```

The bucket is versioned, blocks all public access and refuses requests that
are not sent over TLS (`enforceSSL`). The role trusts EC2 and gets read access
to the bucket through `bucket.grantRead(role)`. The last block fixes the
account and region in `env`. Because both are set, `cdk synth` does not have
to look up an account, and the workflow gives the job no AWS credentials. The
[synth reference][cdk-synth] describes the command.

Run the CLI version check, synthesise the stack into `cdk.out`, and list the
resources of the template with `jq`. `--quiet` keeps `cdk synth` from printing
the whole template, and the notices are switched off:

```bash
npx --no-install cdk --version
npx --no-install cdk synth --app 'node app.js' -o cdk.out --no-version-reporting --no-notices --quiet; echo "exit=$?"
jq -r '.Resources | to_entries[] | "\(.value.Type)  \(.key)"' cdk.out/artifacts.template.json
```

<!-- gate: output -->
```text
2.1151.0 (build a163dc3)
87 feature flags are not configured. Run 'cdk flags --unstable=flags' to learn more.
exit=0
AWS::S3::Bucket  Artifacts82DD59A1
AWS::S3::BucketPolicy  ArtifactsPolicy6E9058CC
AWS::IAM::Role  ReaderF7BF189D
AWS::IAM::Policy  ReaderDefaultPolicy151F3818
```

The CLI printed a notice about feature flags, the exit code was 0, and the
template holds four resources. The bucket and role are the two resources the
program names. `enforceSSL`
created the bucket policy, and `grantRead` created the policy on the role.
Neither was written in the program, which is why step 16 reads the template.

#### Step 16: what a reviewer reads

A reviewer reads the template, not the program. The program shows the intent.
The template shows what the helpers wrote. This step pulls the statements
from the template with `jq`:

```bash
jq -c '.Resources | to_entries[] | select(.value.Type == "AWS::IAM::Policy") | .value.Properties.PolicyDocument.Statement[] | {Action}' cdk.out/artifacts.template.json
jq -c '.Resources | to_entries[] | select(.value.Type == "AWS::S3::BucketPolicy") | .value.Properties.PolicyDocument.Statement[] | {Effect, Action, Condition}' cdk.out/artifacts.template.json
```

<!-- gate: output -->
```text
{"Action":["s3:GetObject*","s3:GetBucket*","s3:List*"]}
{"Effect":"Deny","Action":"s3:*","Condition":{"Bool":{"aws:SecureTransport":"false"}}}
```

The first line is the role policy that `grantRead` wrote. It grants three
action families: `s3:GetObject*`, `s3:GetBucket*` and `s3:List*`. The
Terraform role in `emulator/main.tf` grants only `s3:GetObject`. The CDK role
can read objects, read bucket settings and list the bucket. For an artifact
reader that may be more than you meant to grant. The program has one line
that asks for read access, and the template is where the width of that
request shows.

The second line is the bucket policy that `enforceSSL` wrote. It denies every
S3 action when `aws:SecureTransport` is `false`, which is a request sent over
plain HTTP. Step 10 showed that moto ignores this condition. Its
Deny-when-TLS and Deny-when-not-TLS policies both returned 403 to a plain HTTP
request, so the test could not tell the two apart. The template is the
policy AWS would enforce, and the emulator run does not test it.

When you review a CDK program, look for these things in the template:

- Helpers that widen permissions. `grantRead` is one. Read the actions it
  wrote, not the name of the helper. The Bucket reference also marks the
  `grantRead` method as discouraged in favour of `grants.read()`, so a
  program written today may use the newer form.
- Removal policies. A resource can be kept or deleted when it leaves the
  stack. The Bucket reference gives the default for `removalPolicy` as "The
  bucket will be orphaned", so the bucket stays in the account. Check that the
  policy for each stateful resource is the one you mean.
- Hidden resources. A helper can add resources the program never names, as
  step 15 showed with the two extra resources.
- Defaults. A property the program leaves out still has a value. `enforceSSL`
  is false unless the program sets it, per the
  [CDK Bucket reference][cdk-bucket]. Look for each default that matters to
  the security of the resource, and say it in the review.

Read the output of `cdk synth` for every change, because the template is
what gets deployed. A diff of the program alone misses the helper output.

#### Pulumi, read not run

The Pulumi version of the same bucket and role is a Python program of 48
lines. It is in `programs/pulumi/__main__.py` in the module-authoring example.
It was read and reviewed for this chapter. It was not run, because
`pulumi preview` downloads the AWS provider plugin at run time.

```python
"""The bucket and role of emulator/main.tf, without its TLS-only policy, in Pulumi (Python).

Read and reviewed in chapter 10.09, not run: `pulumi preview` needs the AWS
provider plugin, which Pulumi downloads at run time.
"""
import json

import pulumi_aws as aws

bucket = aws.s3.BucketV2("artifacts", bucket="p10-09-artifacts")

aws.s3.BucketVersioningV2(
    "artifacts",
    bucket=bucket.id,
    versioning_configuration={"status": "Enabled"},
)

aws.s3.BucketPublicAccessBlock(
    "artifacts",
    bucket=bucket.id,
    block_public_acls=True,
    block_public_policy=True,
    ignore_public_acls=True,
    restrict_public_buckets=True,
)

role = aws.iam.Role(
    "reader",
    name="p10-09-artifact-reader",
    assume_role_policy=json.dumps({
        "Version": "2012-10-17",
        "Statement": [{
            "Effect": "Allow",
            "Action": "sts:AssumeRole",
            "Principal": {"Service": "ec2.amazonaws.com"},
        }],
    }),
)

aws.iam.RolePolicy(
    "read",
    name="read-artifacts",
    role=role.id,
    policy=bucket.arn.apply(lambda arn: json.dumps({
        "Version": "2012-10-17",
        "Statement": [{"Effect": "Allow", "Action": "s3:GetObject", "Resource": f"{arn}/*"}],
    })),
)
```

Review it with the same questions as the CDK program. Five points stand out:

- **The policy is built at apply time.** The role policy comes from
  `bucket.arn.apply(lambda arn: json.dumps(...))`. The lambda runs when Pulumi
  knows the bucket ARN, so the program text does not show the final JSON. A
  reviewer needs the rendered policy, not the lambda. This lab did not run
  `pulumi preview`, so it did not look at how the CLI shows that JSON. Do not
  review the lambda by eye and assume the output matches it.
- **Read the policy as written.** The role gets `s3:GetObject` only, on the
  objects in the bucket. That is the same single action as the Terraform role.
  The CDK role from step 16 has three action families, so the two programs
  do not grant the same access even though they describe the same bucket.
- **No bucket policy.** The program writes no bucket policy, so nothing refuses
  plain HTTP. The Terraform module (`tls_only`) and the CDK app
  (`enforceSSL`) both do. The Terraform file also encrypts the bucket with a
  customer-managed KMS key (step 9), and the Pulumi program sets no
  encryption. Diff the three for controls, not only for the role's actions.
- **Secrets end up in state.** A value marked as a secret is stored in the
  stack's state, encrypted with the stack's encryption provider. On Pulumi
  Cloud the default provider is a service-managed key. A DIY backend uses the
  passphrase provider, so there you decide where the passphrase lives. On
  either, decide who can read the state before the first `pulumi up`.
- **Where the state lives.** [Pulumi Cloud][pulumi-state] is the default
  backend. A DIY backend keeps the state in a local file, an S3-compatible
  store, Azure Blob, GCS or PostgreSQL. Whoever runs the backend controls
  who can read the state.

The CLI version this chapter checked is v3.282.0, released 2026-12-20
([release notes][pulumi-release]).

#### CDKTF is archived

CDKTF generates Terraform configuration from a program in a general-purpose
language. Do not start a new project on it. Its README says the project "will
sunset and be archived on December 10, 2025" and that HashiCorp "will no
longer maintain or develop the project". The repository is archived: the GitHub
API showed `archived=true` when this section was checked on 2026-12-21, with
its last push dated 2026-11-18. The last release is v0.21.0, from 2025-06-04.

The README names one way out: `cdktf synth --hcl` writes the Terraform
configuration as HCL, which you can then manage with Terraform or OpenTofu.
See the [repository][cdktf-repo] for the current text.

#### Which one, as a reviewer

The table records only what the sources linked in this section say, as checked
on 2026-12-21.

| Tool | Program in this chapter | Where its state or output goes | Status when checked |
|---|---|---|---|
| Terraform or OpenTofu | HCL module, emulator and module tests | State file; OpenTofu can encrypt state (1.7.0 and later) | Terraform 1.17.3, BUSL 1.1; OpenTofu 1.13.12, MPL 2.0 |
| Pulumi | Python program, read and reviewed only | Pulumi Cloud by default, or a DIY backend; secrets use the stack's encryption provider (a service-managed key on Pulumi Cloud, a passphrase on a DIY backend) | CLI v3.282.0 (2026-12-20) |
| AWS CDK | JavaScript app, run with `cdk synth` offline | CloudFormation template per stack | CLI 2.1151.0, Node.js 22 or later |
| CDKTF | Not used | HCL through `cdktf synth --hcl` | Sunset set for 2025-12-10, repository archived; last release v0.21.0 (2025-06-04) |

Pick the tool your team can review. For a platform team, the deciding question
is what the reviewer reads at the end. Terraform and OpenTofu give a plan that
is plain HCL. Pulumi builds values at run time, so budget time for the policy
a lambda builds. CDK gives a template that you read with `jq`, as step 16 did.
CDKTF is archived, so do not choose it for new work.

For the state and stack questions behind this table, read
[10.02, Stacks, Terragrunt and OpenTofu][r02-stacks].
For the drift and pipeline side, which applies to all four tools, read
[14.07, infrastructure CI/CD and drift detection][c1407].

### Part 6: node images and host configuration

A node takes its configuration in three places: the image it starts from, the
first boot of each new instance, and the changes made to a host that is
already running. This part shows one tool for each. The node itself is a
container, so every command runs on your machine.

The node is not the subject here. [Running Kubernetes yourself][p19]
covers the kubelet, the container runtime, node debugging and Cluster API, and
[10.08][r08-talos] runs Talos, a node OS with no shell, as Docker containers.
Read those for the node. This part only shows how its configuration is made and
checked.

#### Where each one sits

- **The image** is built once and started many times. Every node made from it
  starts with the same contents. The image in this part installs cloud-init,
  chrony and ca-certificates, and sets one sysctl value.
- **Host configuration** changes a host that is already running. Ansible is the
  usual tool. It changes the host, not the image, so a node built later from
  the image does not get the change.
- **cloud-init** runs at first boot of each instance. It compares the instance
  ID it cached with the one it finds, and on a first boot it runs the
  per-instance configuration. On later boots it runs only the per-boot
  configuration. The [first boot explanation][ci-first] has the details.

The image in this part sets the TCP keepalive time to 600. The playbook in step
20 sets it to 300 on a running kind node, a different container from that
image, and the output shows the node reporting 300.

#### Step 17: Packer builds an image

Packer reads an HCL template and runs a builder. This template uses the docker
builder. It starts the base image, runs the provisioners inside a container,
and commits the result as a new image. The container stands in for a machine
image. The build block, with its shell provisioner, carries over to a cloud
builder. The source block and the `docker-tag` post-processor do not. An
amazon-ebs build has its own source, with a base AMI, an instance type and an
SSH user, and no `docker-tag` step, and the provisioner's `apt-get` commands
assume the base image is Ubuntu. This lab does not run amazon-ebs.

The docker builder needs a local Docker Engine. It
[does not support a Docker remote host][packer-docker],
so the build runs on the machine that has the engine.

```hcl
packer {
  required_plugins {
    docker = {
      version = "= 1.1.5"
      source  = "github.com/hashicorp/docker"
    }
  }
}

variable "image_version" {
  type    = string
  default = "0.1.0"
}

# A container image stands in for a machine image. The build block carries
# over to a cloud builder. This source block and the docker-tag post-processor
# do not: an amazon-ebs build has its own source (a base AMI, an instance type,
# an SSH user) and no docker-tag step.
source "docker" "node" {
  image  = "ubuntu@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd" # ubuntu:26.04
  commit = true
  changes = [
    "LABEL org.opencontainers.image.version=${var.image_version}",
  ]
}

build {
  name    = "node-image"
  sources = ["source.docker.node"]

  provisioner "shell" {
    inline = [
      "export DEBIAN_FRONTEND=noninteractive",
      "apt-get update -qq",
      "apt-get install -y -qq --no-install-recommends cloud-init chrony ca-certificates",
      "printf 'net.ipv4.tcp_keepalive_time = 600\\n' > /etc/sysctl.d/90-node-image.conf",
      "apt-get clean && rm -rf /var/lib/apt/lists/*",
    ]
  }

  post-processor "docker-tag" {
    repository = "p10-09/node-image"
    tags       = [var.image_version]
  }
}
```

The base image is pinned by digest, the rule [05.03][c0503]
gives for third-party images. The digest is the index digest of
`ubuntu:26.04`, with the tag in a comment.

The docker plugin is pinned to 1.1.5 with `=` in `required_plugins`. Its
archive was checked against the SHA-256 in the release's checksums file, and
then installed from that local file with `packer plugins install --path`.
`packer validate` and `packer build` need the plugin installed first, and the
lab does that in its tool setup (step 0), before step 17. By hand, on Linux
amd64:

```bash
curl -fsSLO https://releases.hashicorp.com/packer-plugin-docker/1.1.5/packer-plugin-docker_1.1.5_linux_amd64.zip
echo "a91ee2d2f066bed7f8912e5f8d6bb0204df7e07bcbc6723e03b8b4d6437d790f  packer-plugin-docker_1.1.5_linux_amd64.zip" | sha256sum -c -
mkdir plugin && unzip -oq packer-plugin-docker_1.1.5_linux_amd64.zip -d plugin
packer plugins install --path plugin/packer-plugin-docker_v1.1.5_x5.0_linux_amd64 github.com/hashicorp/docker
```

On a Mac, use `shasum -a 256 -c -` and the `darwin_arm64` archive, whose
checksum is on the release page.

The shell provisioner installs cloud-init, chrony and ca-certificates with apt.
The packages are not pinned to a hash, so the build takes what the Ubuntu
archive holds that day. The build prints the versions it got:

```bash
packer validate node.pkr.hcl
packer build node.pkr.hcl 2>&1 | grep -E 'Pulling Docker image|Provisioning with|Committing|Tagging image|Imported Docker image: p10|Builds finished' | cut -c1-150
docker run --rm --read-only --cap-drop ALL --user 65534:65534 "p10-09/node-image:0.1.0" sh -c 'cloud-init --version; dpkg-query -W chrony cloud-init-base'
```

<!-- gate: output -->
```text
The configuration is valid.
==> node-image.docker.node: Pulling Docker image: ubuntu@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd
==> node-image.docker.node: Provisioning with shell script: /tmp/packer-shell787446734
==> node-image.docker.node: Committing the container
==> node-image.docker.node (docker-tag): Tagging image: sha256:25436047ff5f4c6dc7d7cca9a8744d72cb98314b73df61c6b248b1e2de03b4af
==> Builds finished. The artifacts of successful builds are:
--> node-image.docker.node: Imported Docker image: p10-09/node-image:0.1.0 with tags p10-09/node-image:0.1.0
/usr/bin/cloud-init 26.2-0ubuntu1~26.04.3
chrony  4.8-2ubuntu1
cloud-init-base 26.2-0ubuntu1~26.04.3
```

The image is now `p10-09/node-image:0.1.0`. Its cloud-init is 26.2 and its
chrony is 4.8.

#### Packer's licence

Packer is licensed under the Business Source License 1.1 (BUSL 1.1). The
licensor is IBM, which completed its acquisition of HashiCorp on 2025-02-27.
The licence covers Packer 1.10.0 and later. Production use is allowed, except
offering Packer to third parties as a hosted or embedded service that competes
with IBM's paid offerings. Internal use is not a competitive offering. Each
version becomes MPL 2.0 four years after it is published. This was checked on
2026-12-21 against the
[LICENSE file at tag v1.16.3][packer-license].
The
[IBM announcement][ibm-acquisition]
gives the acquisition date.

#### Step 18: cloud-init schema (deliberate failure)

cloud-init can check a cloud-config file against its schema without booting
anything. The
[CLI reference][ci-cli]
gives `cloud-init schema` and its `--config-file` option. The lab runs the
check inside the image it just built, so the check uses the cloud-init that
the image ships. The run is locked down: a read-only root filesystem, a tmpfs
at `/tmp`, all capabilities dropped, no network, a non-root user, and the
file arrives on stdin. The lab script wraps this in a shell helper called
`ci`, which also drops cloud-init's own `WARNING` lines from the output:

```bash
ci() { docker run --rm -i --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --network none --user 65534:65534 "p10-09/node-image:0.1.0" \
  sh -c 'cat > /tmp/user-data && cloud-init schema --config-file /tmp/user-data; echo "exit=$?"' 2>&1 | grep -v WARNING; }
```

The good file is this one:

```yaml
#cloud-config
# First-boot configuration for one node: runs once per instance, as root.
package_update: false
write_files:
  - path: /etc/sysctl.d/91-first-boot.conf
    owner: root:root
    permissions: "0644"
    content: |
      net.ipv4.tcp_keepalive_time = 300
runcmd:
  - [sysctl, --system]
```

The bad file is the same, except that `permissions` is spelled `permission`.
That typo is planted on purpose. Run both:

```bash
ci < user-data.yaml
ci < user-data-bad.yaml
```

<!-- gate: output -->
```text
Valid schema /tmp/user-data
exit=0
Error: Cloud config schema errors: write_files.0: Additional properties are not allowed ('permission' was unexpected)

Error: Invalid schema: user-data

Invalid user-data /tmp/user-data
exit=1
```

The good file passes with `exit=0`. The planted typo fails with `exit=1`. The
error names the key, and that is the failure this step expects. The lab
requires the bad file to fail, so the check would catch a schema that stopped
refusing unknown keys.

A schema check does not cover everything. It checks the keys, their types and
the shape the cloud-config format expects. It does not check that a package
exists, that a command in `runcmd` succeeds, that a file's contents suit the
service, or what the node does at boot. A file can pass the schema and still
break a node. Run the schema check in CI, then test the boot itself on a real
node image.

#### Step 19: a kind node to configure

Ansible needs a node to configure, so step 19 creates a one-node kind cluster.
The node is a container, and Docker can reach it with `docker exec`, which is
what the Ansible connection needs. The lab schedules no workload on the cluster.
The node exists to be configured. The node image is
`kindest/node:v1.37.0`, pinned by digest to
`sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5`.
It is Debian 13 and has no `python3`, which matters in step 20. The cluster
config is the file below, which [`labs/10-09.sh`][labs-script] writes to
`$work/kind.yaml`. It is the node of [00.07][r00-07]
with the same PodSecurity admission file mounted, so `restricted` stays the
cluster default, and with one change a disposable cluster can afford: etcd runs
with `unsafe-no-fsync` because a runner's disk is slow. Never copy that setting
to a cluster you keep. `<repo>` stands for the checkout of the guide:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p10-09-node
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <repo>/full-guide/examples/security-lab/kind/pod-security-admission.yaml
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
```

Before it creates the cluster, the script stops if a cluster named
`p10-09-node` already exists, so its cleanup only ever deletes a cluster this
run made.

```bash
kind create cluster --config "$work/kind.yaml" --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | grep -E 'Ready|Set kubectl|Thanks'
kubectl config current-context
kubectl get nodes --no-headers | awk '{print $1, $2}'
```

Here `$work` is the lab's scratch directory and `$KUBECONFIG` is the
kubeconfig the lab writes. The script also checks the result before it goes on.
If the current kubectl context does not start with `kind-`, the script stops
with an error. That keeps every later step away from a cluster that was not
made here.

<!-- gate: output -->
```text
 • Waiting ≤ 3m0s for control-plane = Ready ⏳  ...
 ✓ Waiting ≤ 3m0s for control-plane = Ready ⏳
 • Ready after 18s 💚
Set kubectl context to "kind-p10-09-node"
kind-p10-09-node
p10-09-node-control-plane Ready
```

#### Step 20: Ansible twice

Ansible reaches the node through the
[community.docker.docker connection][ansible-docker].
That connection uses the Docker CLI to run commands inside the container, so
the container must already exist. There is no SSH. The inventory names the
node container, sets the connection to `community.docker.docker`, and points
`ansible_python_interpreter` at `/usr/bin/python3`. The lab writes it with
`printf`. This is `inventory.ini`:

```ini
[nodes]
p10-09-node-control-plane ansible_connection=community.docker.docker ansible_python_interpreter=/usr/bin/python3
```

The connection plugin comes from the `community.docker` collection, which the
lab installed in its setup (step 0) from two tarballs it had checked against
Galaxy's published SHA-256. The playbook command below needs
`ansible-core` 2.22.1, which came from the hash-pinned lock file
`tools/requirements.txt`. The collection install, run in the directory that
holds the two tarballs, is:

```bash
ansible-galaxy collection install --no-deps -p collections \
  ./community-library_inventory_filtering_v1-1.1.5.tar.gz ./community-docker-5.4.2.tar.gz
export ANSIBLE_COLLECTIONS_PATH="$PWD/collections"
```

The playbook has two plays. The first installs Python on the node, if it is
missing. The second sets the keepalive time. Here it is in full:

```yaml
# Host configuration for one running node: one sysctl value, set the way a
# fleet playbook would set it. Run twice: the first run changes the node, the
# second changes nothing.
- name: Bootstrap Python on a node that has none
  hosts: nodes
  gather_facts: false
  tasks:
    - name: Install python3 when it is missing (raw needs no Python on the node)
      ansible.builtin.raw: >-
        test -x /usr/bin/python3 ||
        { apt-get update -qq && apt-get install -y -qq --no-install-recommends python3 && echo INSTALLED; }
      register: bootstrap
      changed_when: "'INSTALLED' in bootstrap.stdout"

- name: Set the keepalive time on the node
  hosts: nodes
  gather_facts: false
  vars:
    keepalive: "300"
  tasks:
    - name: Persist the value for the next boot
      ansible.builtin.copy:
        dest: /etc/sysctl.d/92-keepalive.conf
        content: "net.ipv4.tcp_keepalive_time = {{ keepalive }}\n"
        owner: root
        group: root
        mode: "0644"

    - name: Read the live value
      ansible.builtin.command: sysctl -n net.ipv4.tcp_keepalive_time
      register: live
      changed_when: false

    - name: Apply it now when it differs
      ansible.builtin.command: sysctl -w net.ipv4.tcp_keepalive_time={{ keepalive }}
      when: live.stdout != keepalive
```

The first play needs its own explanation. The Ansible modules that copy files
and run commands need Python on the node, and this node has none. The
[raw module][ansible-raw]
does not need Python on the remote system, so it can install Python. It also
has no change handler, so the task sets `changed_when` from the output. The
first attempt installed `python3-minimal`. That package lacks the standard
library, and the run failed with `No module named shutil` (a Mac shakedown
whose output was not kept). The playbook therefore installs the full
`python3`.

The playbook is run twice. The first run also prints the inventory:

```bash
cat inventory.ini
ansible-playbook -i inventory.ini playbook.yml 2>&1 | grep -E '^(PLAY RECAP|TASK|ok:|changed:|skipping:|p10-09)' | sed 's/  *: /: /; s/ *unreachable.*//'
```

<!-- gate: output -->
```text
[nodes]
p10-09-node-control-plane ansible_connection=community.docker.docker ansible_python_interpreter=/usr/bin/python3
TASK [Install python3 when it is missing (raw needs no Python on the node)] ****
changed: [p10-09-node-control-plane]
TASK [Persist the value for the next boot] *************************************
changed: [p10-09-node-control-plane]
TASK [Read the live value] *****************************************************
ok: [p10-09-node-control-plane]
TASK [Apply it now when it differs] ********************************************
changed: [p10-09-node-control-plane]
PLAY RECAP *********************************************************************
p10-09-node-control-plane: ok=4    changed=3
```

The first run changes three things: it installs Python, writes the sysctl file,
and applies the value. Then the second run, with the same command and the node
read back:

```bash
ansible-playbook -i inventory.ini playbook.yml 2>&1 | grep -E '^(PLAY RECAP|TASK|ok:|changed:|skipping:|p10-09)' | sed 's/  *: /: /; s/ *unreachable.*//'
docker exec p10-09-node-control-plane sysctl net.ipv4.tcp_keepalive_time
```

<!-- gate: output -->
```text
TASK [Install python3 when it is missing (raw needs no Python on the node)] ****
ok: [p10-09-node-control-plane]
TASK [Persist the value for the next boot] *************************************
ok: [p10-09-node-control-plane]
TASK [Read the live value] *****************************************************
ok: [p10-09-node-control-plane]
TASK [Apply it now when it differs] ********************************************
skipping: [p10-09-node-control-plane]
PLAY RECAP *********************************************************************
p10-09-node-control-plane: ok=3    changed=0
net.ipv4.tcp_keepalive_time = 300
```

The second run changes nothing. That is down to how each task is written, not
to any cleverness in Ansible. The copy task reports a change only when the file
differs. The raw task reports a change only when it printed `INSTALLED`. The
read is a `command` task with `changed_when: false`, so it never counts as a
change. The apply task has a `when` guard, so it runs only when the live value
differs from the wanted one. A `command` task with no `changed_when` and no
guard would report a change on every run, so each one needs its own.

`net.ipv4.tcp_keepalive_time` is a per-network-namespace sysctl, and the node
container has its own network namespace, so the setting should stay inside it
(not measured here: the transcript reads the value only inside the container,
not on the host).

#### Step 21: the footprint

The lab prints what it used, so you can see whether the setup fits your
machine. These are the numbers from the recorded run. The kind node container
used 520.5 MiB. The largest process of each test run peaked at 337 MiB for
`terraform test` and 295 MiB for `tofu test`. Memory pressure averaged 0.00
over 300 seconds. The provider caches were 745 MB and 747 MB, the CDK
`node_modules` was 230 MB, and the node image is 371 MB.

```bash
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' p10-09-node-control-plane
for e in terraform tofu; do d=repo/modules/cluster; [ $e = tofu ] && d=tofu-cluster; peak_rss $e -chdir="$work/$d" test -no-color; done
free -m 2>/dev/null | head -2
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
du -sh "$work/cache-tf" "$work/cache-tofu" "$work/cdk/node_modules" | sed "s#$work/##"
docker images p10-09/node-image --format 'node image {{.Tag}}: {{.Size}}'
```

`peak_rss` is a small helper in the lab script that runs a command and prints
its peak resident set.

<!-- gate: output -->
```text
p10-09-node-control-plane 520.5MiB / 15.61GiB
terraform -chdir=/tmp/tmp.p2h2RMbT5t/repo/modules/cluster: peak resident set 337 MiB, exit 0
tofu -chdir=/tmp/tmp.p2h2RMbT5t/tofu-cluster: peak resident set 295 MiB, exit 0
               total        used        free      shared  buff/cache   available
Mem:           15983        1997        5752          59        8637       13985
some avg10=0.00 avg60=0.00 avg300=0.00 total=225
full avg10=0.00 avg60=0.00 avg300=0.00 total=11
745M    cache-tf
747M    cache-tofu
230M    cdk/node_modules
node image 0.1.0: 371MB
```

Your numbers will differ with your machine, your cache and your image. Use
them to size the lab, not as a promise. The kind node is the largest single
container here, so it is the one to watch if memory runs short.

### Cleanup

The lab script removes what it made when it exits, whether the run passed or
failed. On exit it:

- removes the moto container from the emulator step;
- deletes the kind cluster `p10-09-node`, if the script created it;
- removes the image `p10-09/node-image:0.1.0`;
- deletes the scratch directory the run used.

The script removes only what it made. It stops with exit 2, before it creates
the object, if a container named `p10-09-moto`, an image tagged
`p10-09/node-image:0.1.0` or a kind cluster `p10-09-node` already exists. The
base images it pulled (moto, Ubuntu and the kind node) stay in your local
image store.

If you run these steps by hand, do the same yourself. Leaving the cluster
running keeps its memory in use, and leaving the image keeps its disk. The
recorded run ended with:

<!-- gate: output -->
```text
elapsed: 5 minutes
checks failed: 0
```

## Cited, not run

The lab runs the module and its tests on two engines, the tag consumer, the
emulator, the CDK synth, the image build and the host configuration of one
node. The tools below are named in the text and were not run. Each is listed
with the upstream source it rests on, checked 2026-12-21, so you can run it
yourself once your environment has what it needs.

- **Pulumi `preview` and `up`.** The program in `programs/pulumi` is read and
  reviewed, not run. `pulumi preview` needs the AWS provider plugin, which
  Pulumi downloads at run time, and the lab cannot checksum-pin a download it
  does not control. Pulumi keeps state in Pulumi Cloud by default, or in a DIY
  backend, and secrets use the stack's encryption provider: a service-managed
  key on Pulumi Cloud, the passphrase provider on a DIY backend ([state and
  backends][pulumi-state]). The latest CLI release at the
  time of writing was [v3.282.0][pulumi-release].
- **Packer `amazon-ebs` and `googlecompute`.** The lab builds one image with
  the docker builder, and the image stands in for a machine image. The two
  cloud builders make machine images in an AWS account and in a Google Cloud
  project, which needs a cloud account. See the [Amazon][packer-amazon] and
  [Google Compute][packer-gce] integration pages, and the [docker
  builder][packer-docker] that did run.
- **cloud-init on a real instance.** The lab validates user-data against the
  schema and reads the packages in the image. It does not boot a machine, so
  datasource detection and the per-instance modules at first boot were not
  seen. See the [first boot][ci-first] and [boot stages][ci-boot] pages.
- **Ansible at fleet scale, and kubespray.** One playbook ran against one kind
  node container over the Docker connection. Roles, inventories and dynamic
  inventory for a fleet were not run, and neither was
  [kubespray][kubespray]. The [`raw` module][ansible-raw] page is the source
  for the bootstrap in step 20. The controller needs Python 3.13 or later for
  [ansible-core 2.22.1][ansible-core-pypi].
- **Terratest.** A Go library whose tests "deploy real resources into real
  environments" and must clean up after themselves ([Terratest
  docs][terratest]). It needs a cloud account, so it was not run. The lab's
  tests use `terraform test` and `tofu test` on mock providers.
- **CDKTF.** Archived upstream. Its README says the project would sunset and be
  archived on December 10, 2025, and the last release is v0.21.0 (2025-06-04),
  per the [repository][cdktf-repo]. It was not run.
- **Community pre-commit hooks and the tflint AWS ruleset.** The lab used
  `repo: local` hooks and the terraform ruleset bundled in tflint. The usual
  wrapper is [antonbabenko/pre-commit-terraform][apt-repo], which was not run.
  The AWS ruleset is run in [10.07 Part 2][r07-p2], and the [rule
  list][tflint-rules] covers the bundled terraform rules the lab used.
- **OpenTofu key providers other than pbkdf2, and plan encryption.** The lab
  ran `pbkdf2` with `aes_gcm` on state only. AWS KMS, OpenBao and encryption of
  plan files are in the [state encryption docs][tofu-encryption].
- **Publishing a module to a registry.** The lab consumes the module by git
  tag from a local repository. Registry publishing and registry version
  constraints were not run, and 10.02 already lists a registry as not run. See
  the [module sources][tfsources] and [standard module
  structure][structure] pages.
- **A real AWS apply of the module.** Only mock-provider plans and the moto
  emulation ran, by design, and the emulation is labelled as such. moto does not
  enforce IAM by default ([moto IAM][moto-iam]), and step 10 measured a bucket
  policy condition it ignores. What AWS does with that condition is in the [S3
  example bucket policies][s3-examples].

## How it works under the hood

Most of this module's behaviour comes from Terraform or OpenTofu, not from
the module's own files. Three parts are easy to get wrong: how a mock provider
fills in values, why a tag is the module's version, and how each tool decides
that a change has already happened.

### How a mock provider fills values

A `mock_provider` block does not call AWS. It fills in the values of the
resources that a test plans and applies. The [mocking page][mocking] says a
mock provider generates values only for computed attributes. A number is 0, a
boolean is false, and a string is a random 8-character alphanumeric string.

The two engines handle a computed value at plan time in different ways. Under
Terraform, a computed ARN stays unknown until apply, so the plan passes
without any default. Under OpenTofu, the mock fills the ARN with a random
string at plan time, and the AWS provider rejects that string as an ARN.
Step 12b measured it: Terraform passed the bare file, and OpenTofu failed with
three invalid-ARN errors.

That is why the assertions in the module tests use outputs that are known at
plan time. It is also why the OpenTofu run needs `mock_resource` defaults for the
computed ARNs the AWS provider validates. The lab measured the role and policy
ARNs only. `override_during`, which step 13 shows, is
Terraform's way to override a value during plan, and OpenTofu 1.13.12 refuses
it, so a test file that has to run on both cannot use it.

A nested registry module pulls in its own providers. A provider with no mock
is configured for real. For `tls` that matters: the EKS module reads
`data.tls_certificate`, which fetches the issuer URL over HTTPS, so an unmocked
`tls` provider would make a network call during plan. The module's tests mock
`tls`, `time`, `null` and `cloudinit` as well as `aws`. The other three are
mocked for consistency, not because plan needs them, and the lab did not run
any of the four unmocked, so this is not measured. Those four have no
defaults.

### Why a tag is the module's version

The lock file pins providers. It does not pin module sources. So the source
line in a consumer is the only pin the module has. The form is
`git::URL?ref=TAG`, or a commit SHA in the same place. The
[module sources page][tfsources] says the `ref` can be "any value supported
by git checkout". Without a `ref`, Terraform clones the default branch, and
nothing in the consumer stops the next apply from picking up a new commit.

The reasoning behind pinning is in [10.02][version-modules], under "Version
the modules", and is not repeated here. The `//` in a source selects a
subdirectory of the repository. The sources page does not explain it, so the
lab measured it at step 5.

Use semver for the tag. An output name or a default value is part of the
module's interface. Renaming an output breaks every consumer that reads it,
so that change is a major release, not a minor one. Step 6 plants the mistake
on purpose: `kubeconfig_command` is renamed to `kubeconfig`, and the author
tags the result as a minor release. A consumer that upgrades on a minor
release then breaks, and the tag is the thing that was wrong. A default that
flips from private to public is a breaking change too, even though no output
changes, and the consumer's test only catches it if it asserts on the value.

### How idempotence is decided

For a Terraform or OpenTofu resource, the provider decides whether a change
has happened: the engine compares the desired state in the configuration with
the observed state, and a second plan that shows no changes is the check.

Ansible does not work that way for every module. The `copy` module compares
the file with what it would write and reports a change only when they differ.
The `raw` module has no change handler, so Ansible cannot see whether a `raw`
task changed the host. The playbook has to say so itself, with `changed_when`
to set the result and `when` to decide whether the task runs at all. The same
two keywords decide the result of a `command` task, as step 20 does for the
sysctl value. Write them down next to the task, so the next reader does not
have to guess. The [raw module][ansible-raw] page states the no-handler rule.

## Production notes

> **In production:** pin the module by commit SHA where tag protection is weak.
> A tag can be moved to a new commit. A SHA cannot, so a consumer that pins a
> SHA gets the same code on every run.

> **In production:** never commit `.terraform`. It holds downloaded providers
> and module copies, and it is specific to one machine and one engine. Ignore
> the directory in version control and let `terraform init` or `tofu init`
> rebuild it.

> **In production:** run `pre-commit run --all-files`, `terraform test` and
> `tofu test` in one CI matrix, so that a change cannot pass one engine and
> fail the other unseen. The pipeline layout is in
> [14.07][c1407].

> **In production:** use one engine per state. A state written by OpenTofu can
> be encrypted, and Terraform 1.17.3 has no block for it (step 14). Pick the
> engine for each state file and keep it there.

> **In production:** treat the emulator as a smoke test only. moto refused a
> plain-HTTP write under both of its bucket policies (step 10), so a passing
> moto run says nothing about how a real condition behaves. Any policy with a
> condition needs a check against the real service.

> **In production:** build images in CI, run an image scan at the end of the
> build, and pin the base image by digest. The update flow for those digests
> is in
> [18.05][c1805],
> and the supply-chain controls are in
> [05.03][c0503].

> **In production:** cloud-init and Ansible across a real fleet are cited in
> this section and were not run. Test them against your own hosts before you
> rely on them.

> **In production:** check the Packer licence, in the Packer section above,
> before you offer Packer itself, hosted or embedded, to third parties.

## Quick Reference

Every command below is a form from this chapter's lab that keeps its checks
on: none of them skips a check, a hash or a provider pin.

Run the module tests on Terraform:

```bash
terraform -chdir=modules/cluster test -no-color
```

Run the same tests on OpenTofu, in its own copy of the module (`cp -R
"$SRC/modules/cluster" tofu-cluster`, step 12):

```bash
tofu -chdir=tofu-cluster test -no-color 2>&1 | grep -E '^  run|^Success|^Failure|^tests'
```

Check the module layout:

```bash
find modules/cluster -type f -not -path '*/.terraform/*' | sort
```

Find the pin in the consumer. The line must name a tag or a commit SHA:

```bash
grep -n 'ref=' main.tf
```

Fail if the README is stale. `--output-check` exits non-zero when the file
would change:

```bash
terraform-docs modules/cluster --output-check; echo "exit=$?"
```

Run every hook on every file:

```bash
pre-commit run --all-files
```

Start the moto emulator as the lab does, from a digest, with a read-only
root, no capabilities and a published port on the loopback interface only:

```bash
# motoserver/moto:5.2.7, by the digest of its image index
docker run -d --name p10-09-moto --read-only --tmpfs /tmp --cap-drop ALL \
  --security-opt no-new-privileges --memory 512m --pids-limit 256 \
  --user 65534:65534 -p 127.0.0.1:5055:5000 \
  motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219
```

Synthesise the CDK app without an AWS account:

```bash
npx --no-install cdk synth --app 'node app.js' -o cdk.out --no-version-reporting --no-notices --quiet; echo "exit=$?"
```

Check the Packer template, then build it:

```bash
packer validate node.pkr.hcl
packer build node.pkr.hcl
```

Validate a cloud-init file against the schema, here inside the image the build
made, with nothing writable and no network (step 18 has the `ci` helper):

```bash
ci < user-data.yaml
```

Configure the hosts named in an inventory file:

```bash
ansible-playbook -i inventory.ini playbook.yml
```

The checklist for a module before a tag is cut:

- [ ] The module has the standard files at its root: README.md, main.tf,
  variables.tf and outputs.tf, with examples in `examples/` and nested
  modules in `modules/`. See the
  [module structure][structure]
  page.
- [ ] Every consumer pins the module with `?ref=` set to a tag or a commit
  SHA. No consumer reads a branch.
- [ ] Every provider a nested module uses has a `mock_provider` block in the
  tests, at least any that would make a network call (`tls` here).
- [ ] Every computed ARN the AWS provider validates has a `mock_resource`
  default, so `tofu test` passes.
- [ ] Each output and default change has a semver bump that matches it. A
  renamed output is a major release.
- [ ] `terraform-docs --output-check` passes, so the README is not stale.
- [ ] `pre-commit run --all-files` passes on a clean checkout.
- [ ] The public endpoint is off by default, and `0.0.0.0/0` is refused by a
  validation that a test exercises.
- [ ] `terraform test` and `tofu test` both pass in CI. Any image CI builds is
  scanned and starts from a base pinned by digest.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **A module's default sets the API endpoint to accept traffic from
   `0.0.0.0/0`. A caller who takes every default never sees that value. What
   catches it, and where should the fix go?**
    <details><summary>Show answer</summary>

    A test that plans the module on a mock provider with the default in place.
    The multi-region copy of the module once had exactly this default, and the
    lab's module turns it into a refusal: a `validation` block on the CIDR
    variable rejects `0.0.0.0/0`, and the `open_world_cidr_is_refused` run uses
    `expect_failures` to prove it still does (step 4). The fix goes in
    `variables.tf`, so every caller gets the safe value and the refusal, not
    only the callers who read the docs. The check refuses the literal string
    and nothing wider: `::/0` and two half-ranges pass it, so a policy check on
    the plan (10.07) still has a job. A linter does not catch this on its own:
    the tflint terraform ruleset checks structure and documentation, and does
    not know what an open CIDR means.

    </details>

2. **A bucket policy denies requests that are not sent over TLS. A test runs
   the policy against moto 5.2.7, and a plain-HTTP PutObject returns 403. Does
   that prove the condition is right? What would?**
    <details><summary>Show answer</summary>

    No. moto enforces the Deny but ignores its Condition. A policy that denies
    when the request is not TLS and a policy that denies when it is TLS both
    return 403 to a plain-HTTP request. The emulator shows that the policy is
    attached and that something is denied. It does not show that the condition
    is right. Check the condition against the S3 example policies for
    `aws:SecureTransport` ([S3 example bucket policies][s3-examples]), where
    AWS would deny plain HTTP under the first policy and allow it under the
    second. The check that settles it is a request to the real service.

    </details>

3. **A test asserts on an output that the module computes from its inputs. Why
   does that assertion work on a mock provider, when an assertion on a random
   ID would not?**
    <details><summary>Show answer</summary>

    A mock provider generates values only for computed attributes, and it fills
    them with made-up values: a number is 0, a boolean is false, and a string
    is a random eight-character string. A value the module computes from its
    inputs is known at plan time, so the assertion checks the module's own
    logic. A random ID comes from the mock, so an assertion on it would only
    check the mock. See [mocking in `terraform test`][mocking].

    </details>

4. **The module's own tests read `../../`, the working tree. A consumer test
   calls the module from a git tag. What can the consumer test catch that the
   module's test cannot?**
    <details><summary>Show answer</summary>

    The module's test sees the files on disk, including files nobody committed,
    and whatever is checked out. The consumer test sees only what the tag
    holds. It catches a tag that leaves out a file, a tag that points at the
    wrong content, and a source address that does not resolve for an outside
    caller. The examples use `../../` on purpose, so the tests run the working
    tree. The consumer root is the check that the tagged module works for a
    caller who only has the tag. The source forms are in [module
    sources][tfsources].

    </details>

5. **A release renames the output `kubeconfig_command` to `kubeconfig`. Every
   caller that reads the old name breaks. Which version bump does the release
   need?**
    <details><summary>Show answer</summary>

    A major bump. Under semantic versioning, removing or renaming an output is
    a breaking change, and a minor bump tells callers they can upgrade without
    changes. The lab makes this mistake on purpose in step 6: it renames the
    output and tags a minor release, so the reader can see what a consumer
    meets.

    </details>

6. **What does `terraform-docs --output-check` protect, and what does its
   failure look like?**
    <details><summary>Show answer</summary>

    It protects the README from going stale. The generated text between the
    `<!-- BEGIN_TF_DOCS -->` and `<!-- END_TF_DOCS -->` markers must match what
    terraform-docs would write from the module's variables and outputs. With
    `--output-check`, the command exits non-zero when the file would change, so
    a check run in CI fails when someone adds an input and forgets to
    regenerate the README. Step 3 of the lab shows that failure on purpose. The
    inject mode and the markers are described in the [terraform-docs output
    reference][tfdocs-output].

    </details>

7. **OpenTofu needs `mock_resource` blocks with ARN defaults. Terraform passes
   the same file without them. Why?**
    <details><summary>Show answer</summary>

    OpenTofu fills a computed string with a random string at plan time. The AWS
    provider rejects a random string as an ARN, so the plan fails. Terraform
    leaves those values unknown at plan time, so the same file passes. A
    `mock_resource` block with a default ARN gives OpenTofu a value the
    provider accepts. Without the defaults, the lab measured three invalid-ARN
    errors and one failed run (step 12b).

    </details>

8. **A stack calls `grantRead` once on a bucket. What does `cdk synth` show
   that the program does not?**
    <details><summary>Show answer</summary>

    The IAM actions the call grants. The synthesised policy carries
    `s3:GetObject*`, `s3:GetBucket*` and `s3:List*`, which is wider than the
    one-line call suggests. The Terraform role in the lab grants only
    `s3:GetObject` for the same purpose. A reviewer reads the template for the
    policy that ships, not the program. The helper is described in the
    [CDK `Bucket` reference][cdk-bucket], and step 16 of the lab shows the
    template.

    </details>

9. **The second run of the playbook changes nothing. What does that show, and
   what would make a command task fail the same check?**
    <details><summary>Show answer</summary>

    Idempotence: running the same playbook again leaves the host in the state
    the first run left it. In the lab, the task that applies the value reads
    the live value first, and it is skipped on the second run because the value
    already matches. A command task that runs its command every time reports a
    change on every run, even when its result is right, so it fails this check.
    Step 20 shows both runs.

    </details>

10. **Which of Packer, cloud-init and Ansible runs on every boot of a host?**
    <details><summary>Show answer</summary>

    cloud-init. On a first boot it runs its per-instance configuration. On
    later boots it runs only the per-boot configuration, which is why the
    per-boot modules run every time. Packer runs once, when it builds the
    image, and Ansible runs from a controller when someone starts
    `ansible-playbook`. The lab builds the image in step 17 and configures the
    node in step 20. The first-boot split is in the [cloud-init first boot
    reference][ci-first].

    </details>

## Further reading

Cited upstream, checked 2026-12-21. The lab runs the tools named in this
chapter. These pages are the reference for each one.

- Brikman, *Terraform: Up and Running*, 3rd edition (O'Reilly, 2022), for the
  state, module and plan/apply model this chapter assumes. It predates
  `terraform test`, so use the Terraform pages below for that.
- [10.07, Part 3][r07-p3]: the mock-provider lab this chapter builds on.
- [Module structure][structure]: the standard files, and the rule that an
  example's source is the address an outside caller would use.
- [Module sources][tfsources]: the `git::` form with `ref=`, and the `//`
  subdirectory form.
- [Mocking in `terraform test`][mocking]: the mock provider and the values it
  generates.
- [State encryption in OpenTofu][tofu-encryption]: the encryption block and
  the `TF_ENCRYPTION` variable.
- [terraform-docs output configuration][tfdocs-output]: the inject mode and
  its markers.
- [tflint terraform ruleset][tflint-rules]: the rules the preset enables, and
  the `all` setting.
- [pre-commit][precommit]: hooks, `repo: local`, and `pre-commit run
  --all-files`.
- [moto server mode][moto-server] and [moto IAM][moto-iam]: why moto does not
  enforce IAM by default.
- [CDK `synth` reference][cdk-synth] and [CDK versioning][cdk-versioning]: the
  cloud assembly, and the separate CLI and library version lines.
- [Pulumi state and backends][pulumi-state]: the state backends, and where
  secrets live.
- [Packer docker builder][packer-docker]: the commit and export modes.
- [cloud-init CLI reference][ci-cli], [first boot][ci-first] and
  [boot stages][ci-boot]: the schema check, the per-instance and per-boot
  split, and the stages a boot passes through.
- [Ansible `raw` module][ansible-raw] and [community.docker docker
  connection][ansible-docker]: the module that needs no Python on the target,
  and the connection that uses the Docker CLI.

[c0503]: ../05-security/03-supply-chain.md
[c1401]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[c1407]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[c1805]: ../18-devsecops-practice/05-dependency-attacks-and-update-automation.md
[p19]: ../19-running-kubernetes-yourself/README.md
[r00-07]: ../00-foundations/07-local-cluster-setup.md
[r02]: 02-provisioning-and-iac.md
[r02-stacks]: 02-provisioning-and-iac.md#stacks-terragrunt-and-opentofu
[r07]: 07-iac-scanning-and-cloud-iam-guardrails.md
[r07-p2]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-2-tflint
[r07-p3]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-3-terraform-test-with-a-mock-provider
[r07-p5]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-5-secrets-out-of-state-moved-and-import-blocks-on-kind
[r08-talos]: 08-self-managed-and-bare-metal.md#part-2-talos-linux-as-docker-containers
[version-modules]: 02-provisioning-and-iac.md#version-the-modules
[evidence]: ../examples/security-lab/evidence/10-09.txt
[kind-config]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[labs-script]: ../examples/security-lab/labs/10-09.sh
[module-dir]: ../examples/bookstore-platform/terraform/module-authoring/modules/cluster/README.md

[ansible-core-pypi]: https://pypi.org/project/ansible-core/2.22.1/ "checked 2026-12-21"
[ansible-docker]: https://docs.ansible.com/projects/ansible/latest/collections/community/docker/docker_connection.html "checked 2026-12-21"
[ansible-raw]: https://docs.ansible.com/projects/ansible/latest/collections/ansible/builtin/raw_module.html "checked 2026-12-21"
[apt-repo]: https://github.com/antonbabenko/pre-commit-terraform "checked 2026-12-21"
[cdk-bucket]: https://docs.aws.amazon.com/cdk/api/v2/docs/aws-cdk-lib.aws_s3.Bucket.html "checked 2026-12-21"
[cdk-split]: https://aws.amazon.com/blogs/opensource/aws-cdk-is-splitting-construct-library-and-cli/ "checked 2026-12-21"
[cdk-synth]: https://docs.aws.amazon.com/cdk/v2/guide/ref-cli-cmd-synth.html "checked 2026-12-21"
[cdk-versioning]: https://docs.aws.amazon.com/cdk/v2/guide/versioning.html "checked 2026-12-21"
[cdktf-repo]: https://github.com/hashicorp/terraform-cdk "checked 2026-12-21"
[ci-boot]: https://docs.cloud-init.io/en/latest/explanation/boot.html "checked 2026-12-21"
[ci-cli]: https://docs.cloud-init.io/en/latest/reference/cli.html "checked 2026-12-21"
[ci-first]: https://docs.cloud-init.io/en/latest/explanation/first_boot.html "checked 2026-12-21"
[eks-versions]: https://github.com/terraform-aws-modules/terraform-aws-eks/blob/v20.37.2/versions.tf "checked 2026-12-21"
[ibm-acquisition]: https://newsroom.ibm.com/2025-02-27-ibm-completes-acquisition-of-hashicorp,-creates-comprehensive,-end-to-end-hybrid-cloud-platform "checked 2026-12-21"
[kubespray]: https://github.com/kubernetes-sigs/kubespray "checked 2026-12-21"
[mocking]: https://developer.hashicorp.com/terraform/language/tests/mocking "checked 2026-12-21"
[moto-iam]: https://docs.getmoto.org/en/latest/docs/iam.html "checked 2026-12-21"
[moto-server]: https://docs.getmoto.org/en/latest/docs/server_mode.html "checked 2026-12-21"
[npm-cdk]: https://registry.npmjs.org/aws-cdk/latest "checked 2026-12-21"
[packer-amazon]: https://developer.hashicorp.com/packer/integrations/hashicorp/amazon "checked 2026-12-21"
[packer-docker]: https://developer.hashicorp.com/packer/integrations/hashicorp/docker/latest/components/builder/docker "checked 2026-12-21"
[packer-gce]: https://developer.hashicorp.com/packer/integrations/hashicorp/googlecompute "checked 2026-12-21"
[packer-license]: https://raw.githubusercontent.com/hashicorp/packer/v1.16.3/LICENSE "checked 2026-12-21"
[precommit]: https://pre-commit.com/ "checked 2026-12-21"
[pulumi-release]: https://github.com/pulumi/pulumi/releases/tag/v3.282.0 "checked 2026-12-21"
[pulumi-state]: https://www.pulumi.com/docs/iac/concepts/state-and-backends/ "checked 2026-12-21"
[run-1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50846327682
[run-2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50847643881
[run-3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50857443421
[run-4]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50911208380
[s3-examples]: https://docs.aws.amazon.com/AmazonS3/latest/userguide/example-bucket-policies.html "checked 2026-12-21"
[structure]: https://developer.hashicorp.com/terraform/language/modules/develop/structure "checked 2026-12-21"
[terratest]: https://terratest.gruntwork.io/docs/ "checked 2026-12-21"
[tf-changelog-19]: https://github.com/hashicorp/terraform/blob/v1.9/CHANGELOG.md "checked 2026-12-21"
[tf-changelog-111]: https://github.com/hashicorp/terraform/blob/v1.11/CHANGELOG.md "checked 2026-12-21"
[tf-license]: https://raw.githubusercontent.com/hashicorp/terraform/v1.17.3/LICENSE "checked 2026-12-21"
[tf-release]: https://releases.hashicorp.com/terraform/1.17.3/ "checked 2026-12-21"
[tfdocs-output]: https://terraform-docs.io/user-guide/configuration/output/ "checked 2026-12-21"
[tflint-rules]: https://github.com/terraform-linters/tflint-ruleset-terraform/blob/main/docs/rules/README.md "checked 2026-12-21"
[tflint-config]: https://github.com/terraform-linters/tflint-ruleset-terraform/blob/main/docs/configuration.md "checked 2026-12-21"
[tfsources]: https://developer.hashicorp.com/terraform/language/modules/sources "checked 2026-12-21"
[tofu-changelog-17]: https://github.com/opentofu/opentofu/blob/v1.7/CHANGELOG.md "checked 2026-12-21"
[tofu-changelog-18]: https://github.com/opentofu/opentofu/blob/v1.8/CHANGELOG.md "checked 2026-12-21"
[tofu-encryption]: https://opentofu.org/docs/language/state/encryption/ "checked 2026-12-21"
[tofu-license]: https://github.com/opentofu/opentofu/blob/main/LICENSE "checked 2026-12-21"
[tofu-release]: https://github.com/opentofu/opentofu/releases/tag/v1.13.12 "checked 2026-12-21"
