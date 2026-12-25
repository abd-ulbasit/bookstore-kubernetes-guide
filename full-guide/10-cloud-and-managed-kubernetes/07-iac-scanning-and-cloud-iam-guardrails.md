# IaC scanning and cloud IAM guardrails

> Two free scanners read one weak Terraform fixture, and neither reports the
> role a Pod uses to reach the cloud. A plan-time test and a guardrail over the
> plan JSON catch it. The lab also keeps a secret out of Terraform state,
> refactors with `moved` and `import` blocks. The chapter then sets out the
> order in which AWS evaluates IAM policy, from the documentation. The chapter
> then sets the provider security services for EKS, GKE and AKS side by side.
> The lab needs no cloud account.

**Estimated time:** ~40 min read · ~15 min hands-on (the script runs about 3
min on a runner, longer on a slow link)

**Prerequisites:** [Part 10 ch.02][p10-02] (Terraform, Trivy triage,
exceptions) · [Part 10 ch.03][p10-03] (IRSA and the trust policy) ·
[Part 05 ch.07][p05-07] (Conftest on plan JSON) · [Part 05 ch.09][p05-09]
(the exceptions registry) · [Part 14 ch.01][p14-01] (state sensitivity) ·
[Part 14 ch.05][p14-05] (the SCP example) · [Part 14 ch.07][p14-07] (GitHub
OIDC to AWS, and drift)

**You'll know after this:**

- run Trivy and Checkov on one fixture, say which findings only one of them
  reports, and say what neither reports and which layer catches it
- write a `terraform test` run with `command = plan` and a mock provider
- read a saved plan with `terraform show -json`, and apply a guardrail to it
- keep a secret out of state with a write-only argument, and say what still
  reaches the cluster
- use `moved` and `import` blocks, and plan 0 destroy and 0 replace
- say the order in which AWS checks explicit deny, SCP, resource policy,
  identity policy, permissions boundary and session policy
- for EKS, GKE and AKS, name the audit-log service and the node sensor of
  each provider and the unit it is billed in, and name Azure Policy as the AKS
  admission service

<!-- tags: security, devsecops, iac, terraform, trivy, checkov, tflint, terraform-test, iam, permission-boundary, scp, passrole, workload-identity-federation, cspm, falco, eks, gke, aks, gatekeeper -->

## Why this exists

A scanner reads text. A plan shows what the next apply will do. The account
enforces what it allows, whatever the code and the plan said. Each answers a
different question, and each misses something the others see.

The guide's own pipeline shows the gap. The threats table in
[14.07][p14-07] says that pipeline runs no IaC scanner and no policy check on
the saved plan. A pipeline like that can apply a wildcard role, because
nothing reads the role before it exists. [10.02][p10-02] runs `trivy config`
by hand. This chapter adds the other checks and says what each one cannot
see.

The lab uses its own weak fixture, not the platform Terraform tree in
`examples/bookstore-platform/terraform`. This chapter does not scan that tree
and did not run anything against it.

## Mental model

Four layers, in order. Each leaves a record a reviewer can read, and each
misses something the next one sees.

1. **Scan the source.** A static scanner reads the `.tf` text and matches
   rules. It does not know what a value becomes at plan time.
2. **Test the module at plan time.** `terraform test` runs the module's own
   assertions. With `command = plan` nothing is created, and a mock provider
   stands in for AWS.
3. **Read the plan.** `terraform show -json` on a saved plan lists every
   action and every value Terraform will write. A guardrail over that JSON
   checks what the account would become.
4. **Enforce in the account.** A permissions boundary or an SCP refuses a
   call at runtime, whatever the code and the plan said.

The lab runs layers 1 to 3 with no account. Layer 4 needs an account, so it is
cited, not run. Part 5 of the lab adds one more question that has nothing to
do with IAM: which of these files hold a secret.

## Threats and controls

Each threat is specific to IaC scanning and cloud IAM. Each control is one the
lab runs or the chapter cites.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Wildcard or escalating IAM policy, such as `iam:PassRole` on `*` | Scope PassRole to one role with `iam:PassedToService`, refuse `*` in the plan guardrail, and put a boundary on each role | [Part 10 ch.03][p10-03] |
| Wildcard OIDC trust subject, so any service account or workflow can assume the role | A variable validation that refuses it, tested with `expect_failures`, and the same rule in the plan guardrail | [Part 14 ch.07][p14-07] |
| Secret in state and plan | Write-only arguments and ephemeral values, so neither file holds the value | [Part 14 ch.01][p14-01] |
| Destructive refactor, a rename that deletes and recreates | `moved` and `import` blocks, and a plan that shows 0 destroy and 0 replace before apply | [Part 10 ch.02][p10-02] |
| Scanner blind spot, a finding no tool reports | Two scanners plus a plan guardrail, and a test that says what each misses | [Part 05 ch.07][p05-07] (Conftest on plan JSON) |
| Kubernetes-to-cloud pivot through an overbroad controller role | An IRSA trust scoped to one service account, a boundary on the role, and an SCP in the account | [Part 10 ch.06][p10-06]; [Part 14 ch.05][p14-05] (the SCP example) |
| Stale scanner exception that outlives its reason | An inline skip with a reason, and a dated registry entry that expires | [Part 05 ch.09][p05-09] |

## Diagrams

### Diagram A: the four layers

```mermaid
flowchart TD
    L1["1. Scan the source<br/>Trivy 0.76.1, Checkov 3.4.14<br/>Trivy: 14 findings, none on the wildcard policy<br/>Checkov: 29 failed, 9 on the wildcard policy<br/>Neither: aws_iam_role.irsa"]
    L2["2. Test the module at plan time<br/>terraform test, command = plan, mock provider<br/>3 runs pass; the AES256 regression fails"]
    L3["3. Read the plan<br/>terraform show -json, plan-guard.jq<br/>4 violations, 2 on aws_iam_role.irsa"]
    L4["4. Enforce in the account<br/>Identity policy, boundary, SCP, resource policy<br/>Not run in the lab: needs an account"]
    L1 --> L2 --> L3 --> L4
```

Each arrow says that what a layer misses is the next layer's job. The last
box is the one the lab cannot run.

### Diagram B: IAM evaluation, in the order AWS checks

An explicit deny in any policy wins. Then the SCP must allow, because it limits
every request by a principal in a member account, whatever the identity and
resource policies say. Only then do the identity-side layers and the resource
policy decide, in one account ([evaluation order][aws-eval-order]).

```text
  explicit Deny anywhere?  --- yes --> DENIED
        | no
        v
  SCP allows?              --- no  --> DENIED
        | yes
        v
  +- identity policy allows
  |  AND permissions boundary allows      --+
  |  AND session policy allows (if any)     +--> ALLOWED
  +- OR a resource policy names the         |
     principal directly (a role session   --+
     ARN or an IAM user ARN)
```

A resource policy that names the role ARN is still capped by the boundary and
the session policy. One that names a role session ARN or a user ARN is not.
Neither case gets past the SCP.

A scan of one policy file sees one box of this picture. A clean scan therefore
does not settle what a role can do.

## Hands-on with the Bookstore

This section puts two free scanners on one deliberately weak Terraform
fixture. You compare what each reports and then look at the IAM problem
neither reports. tflint checks the Terraform code itself, `terraform test`
checks a module, and a guardrail reads a plan. Part 5 uses a kind cluster you
own to look inside Terraform state.

Nothing here creates infrastructure in a cloud. The fixtures use fake
credentials and skip every call to AWS, and no plan is applied to AWS. The
weak fixture is a never-applied fixture: it holds `0.0.0.0/0` and a wildcard
policy on purpose, and its `main.tf` says so in a `# WEAK ON PURPOSE` comment.

### Lab header

- **Tier:** A. Parts 1 to 4 need no cluster. Part 5 uses a kind cluster (kind
  v0.33.0, node Kubernetes v1.37.0, kubectl v1.37.2) and runs only when the
  kubectl context starts with `kind-`. Run it only against a kind cluster you
  own.
- **Versions:** Terraform 1.17.3, Trivy 0.76.1, Checkov 3.4.14, tflint 0.66.0
  with tflint-ruleset-aws 0.50.0, AWS provider 6.75.0, kubernetes provider
  3.6.0, random provider 3.9.1.
- **Script and transcript.**
  [`labs/10-07.sh`](../examples/security-lab/labs/10-07.sh) runs every step
  below. Its recorded output is
  [`evidence/10-07.txt`](../examples/security-lab/evidence/10-07.txt), from
  [GitHub Actions run 48677652989][actions-run]. That was the third run of the
  script. The script needs `curl`, `jq`, `unzip`, `tar` and `python3` with
  `venv`, and runs on Linux (x86-64 or arm64) and macOS on Apple silicon.
- **Downloads.** Every tool is downloaded at a pinned release and checked
  against its published SHA-256. The Checkov wheel is checked the same way,
  but Checkov's own dependencies resolve from PyPI unpinned, and Trivy fetches
  its check bundle at run time (see Production notes).
- **Cloud.** Nothing reaches a cloud. The AWS provider runs with fake static
  keys and `skip_*` flags, the mock provider runs in memory, and nothing is
  applied to AWS. The provider security services section was read from vendor
  pages on 2026-12-21 and not run.
- **Cluster.** Part 5 creates only two namespaces, `p10-07-app` and
  `p10-07-clickops`, both labelled `restricted`, and Secrets in the first. It
  runs no Pod, so the Pod baseline has nothing to apply, and no image is
  pinned. Terraform destroys what it created and the script deletes both
  namespaces.
- **Checks.** The script has 19 `check` lines and exits non-zero if any fails.
  The recording ends with `checks failed: 0`.
- **What did not work the first time.** On the runner, run 1 worked except one
  `jq` line in part 5: it called `keys` on a Secret's `data`, which a
  write-only Secret does not have in state, and failed with `null (null) has
  no keys`. The line now reads `(.data // {})`. Run 2 had no failure, and run
  3 only added probes: each Secret named in the `terraform show` output, and
  the hand-added labels applied in step 9b. Before the first runner run, parts
  1 to 4 ran on a Mac, where two things failed: the mock provider rejected an
  account ID that was not 12 digits, so the module takes `account_id` and
  builds its ARNs, and indexing a set with `rule[0]` failed, so the assertion
  uses a `for` expression.

**Run it with its script.** The blocks below show what
[labs/10-07.sh](../examples/security-lab/labs/10-07.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-07.sh`.

### Part 1: two scanners, one weak fixture

The fixture is a root module in a directory called `weak`. Its provider block
holds fake keys and turns off every call to AWS, so nothing in it can reach an
account.

```hcl
# weak/providers.tf: offline plans. Nothing here can reach an account.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "offline"
  secret_key                  = "offline"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
```

`weak/versions.tf` pins Terraform `>= 1.11` and the AWS provider `6.75.0`.
`weak/main.tf` holds a few resources of the kinds the scanners check, two IAM
policies, and an IAM role for a Kubernetes service account.

```hcl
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
```

**Step 0: install the tools.** The script downloads each tool at a pinned
release and compares its SHA-256 with the value the publisher lists. It
refuses a mismatch. Each download that matches prints a `verified` line.

<!-- gate: output -->

```text
verified tf.zip sha256 c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
verified trivy.tgz sha256 c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
verified tflint.zip sha256 22be11cadc25cd02401e94c0ccc91aa63467debb8485c2a755d98f4c0a9d1e2e
verified checkov-3.4.14-py3-none-any.whl sha256 8d3f647d24efd27552aed22084067afef080e767be91dc7c4c24d5f77fb021cc
```

Checkov publishes no release assets on GitHub, so the script checks the wheel
against the digest PyPI publishes for it ([PyPI metadata][pypi]).

```bash
terraform version | head -1; trivy --version | head -1; tflint --version | head -1; checkov --version
```

<!-- gate: output -->

```text
Terraform v1.17.3
Version: 0.76.1
TFLint version 0.66.0
3.4.14
```

**Step 1: Trivy on the fixture.** The `--skip-dirs .terraform` flag matters
once a directory has been initialised; [10.02][p10-02] covers that and how to
triage Trivy output. Trivy 0.77.0 was the latest release when this chapter was
checked. The lab keeps 0.76.1, the version the guide's gates pin, so the
output below matches.

```bash
trivy config --quiet --format json --skip-dirs .terraform weak > trivy-weak.json
jq -r '.Results[]?.Misconfigurations[]? | "\(.ID) \(.Severity) \(.CauseMetadata.Resource)"' trivy-weak.json | sort
```

<!-- gate: output -->

```text
AWS-0026 HIGH aws_ebs_volume.scratch
AWS-0027 LOW aws_ebs_volume.scratch
AWS-0028 HIGH aws_instance.bastion
AWS-0086 HIGH aws_s3_bucket.artifacts
AWS-0087 HIGH aws_s3_bucket.artifacts
AWS-0089 LOW aws_s3_bucket.artifacts
AWS-0090 MEDIUM aws_s3_bucket.artifacts
AWS-0091 HIGH aws_s3_bucket.artifacts
AWS-0093 HIGH aws_s3_bucket.artifacts
AWS-0094 LOW aws_s3_bucket.artifacts
AWS-0107 HIGH aws_security_group.admin
AWS-0131 HIGH aws_instance.bastion
AWS-0132 HIGH aws_s3_bucket.artifacts
AWS-0342 MEDIUM data.aws_iam_policy_document.controller
```

Trivy reports 14 findings on five resources, and none on the wildcard policy
document `aws_iam_policy_document.wildcard`. The policy is not clean. Trivy's
wildcard check, AWS-0057, carries `deprecated: true` in its metadata, so it
does not fire ([rule source][trivy-0057]). AWS-0342 fires on the controller
policy, and step 6 shows what it does and does not read.

**Step 2: Checkov on the same fixture.** Checkov 3.4.14 reports 31 passed and
29 failed.

```bash
checkov -d weak --framework terraform --compact --quiet --skip-path .terraform -o json 2>/dev/null > checkov-weak.json
jq -r '.summary | "passed \(.passed) failed \(.failed) skipped \(.skipped) checkov \(.checkov_version)"' checkov-weak.json
jq -r '.results.failed_checks[] | "\(.check_id) \(.resource)"' checkov-weak.json | sort
```

<!-- gate: output -->

```text
passed 31 failed 29 skipped 0 checkov 3.4.14
CKV2_AWS_40 aws_iam_policy_document.wildcard
CKV2_AWS_41 aws_instance.bastion
CKV2_AWS_5 aws_security_group.admin
CKV2_AWS_6 aws_s3_bucket.artifacts
CKV2_AWS_61 aws_s3_bucket.artifacts
CKV2_AWS_62 aws_s3_bucket.artifacts
CKV_AWS_1 aws_iam_policy_document.wildcard
CKV_AWS_107 aws_iam_policy_document.wildcard
CKV_AWS_108 aws_iam_policy_document.wildcard
CKV_AWS_109 aws_iam_policy_document.controller
CKV_AWS_109 aws_iam_policy_document.wildcard
CKV_AWS_110 aws_iam_policy_document.controller
CKV_AWS_110 aws_iam_policy_document.wildcard
CKV_AWS_111 aws_iam_policy_document.controller
CKV_AWS_111 aws_iam_policy_document.wildcard
CKV_AWS_126 aws_instance.bastion
CKV_AWS_135 aws_instance.bastion
CKV_AWS_144 aws_s3_bucket.artifacts
CKV_AWS_145 aws_s3_bucket.artifacts
CKV_AWS_18 aws_s3_bucket.artifacts
CKV_AWS_189 aws_ebs_volume.scratch
CKV_AWS_21 aws_s3_bucket.artifacts
CKV_AWS_24 aws_security_group.admin
CKV_AWS_3 aws_ebs_volume.scratch
CKV_AWS_356 aws_iam_policy_document.controller
CKV_AWS_356 aws_iam_policy_document.wildcard
CKV_AWS_49 aws_iam_policy_document.wildcard
CKV_AWS_79 aws_instance.bastion
CKV_AWS_8 aws_instance.bastion
```

The block lists all 29 failed checks. Checkov fails 9 of them on the wildcard
policy document, among them CKV_AWS_1, CKV_AWS_49 and CKV_AWS_110, and 4 on
the controller policy.

**Step 3: findings per resource.** The two lists count differently, so the
script groups them by resource. The wildcard policy document is the row to
read.

```bash
jq -rn --slurpfile t trivy-weak.json --slurpfile c checkov-weak.json '
  ([$t[0].Results[]?.Misconfigurations[]? | {r: (.CauseMetadata.Resource | sub("^data\\."; "")), tool: "trivy"}]
   + [$c[0].results.failed_checks[] | {r: .resource, tool: "checkov"}])
  | group_by(.r) | .[]
  | "\(.[0].r) trivy=\([.[] | select(.tool == "trivy")] | length) checkov=\([.[] | select(.tool == "checkov")] | length)"' | column -t
```

<!-- gate: output -->

```text
aws_ebs_volume.scratch              trivy=2  checkov=2
aws_iam_policy_document.controller  trivy=1  checkov=4
aws_iam_policy_document.wildcard    trivy=0  checkov=9
aws_instance.bastion                trivy=2  checkov=5
aws_s3_bucket.artifacts             trivy=8  checkov=7
aws_security_group.admin            trivy=1  checkov=2

check ok: Trivy reports nothing on the wildcard policy document

check ok: Checkov reports CKV_AWS_49 and CKV_AWS_1 on the wildcard policy document

check ok: both tools report the PassRole controller policy
```

**Step 4: the same wildcard written inline.** The script writes the same
`Action = "*"` statement as an inline policy and scans it again.

```hcl
resource "aws_iam_policy" "inline" {
  name = "inline-wildcard"
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "*", Resource = "*" }]
  })
}
```

```bash
echo "trivy findings: $(trivy config --quiet --format json inline | jq '[.Results[]?.Misconfigurations[]?] | length')"
echo "checkov failed checks: $(checkov -d inline --framework terraform --quiet --compact -o json 2>/dev/null | jq '.summary.failed')"
```

<!-- gate: output -->

```text
trivy findings: 0
checkov failed checks: 9
```

The result does not depend on how the policy is written. A Trivy-only
pipeline has no wildcard check to fail on, and Checkov's wildcard checks, such
as CKV_AWS_1 and CKV_AWS_49, still fire.

**Step 5: the trust policy on `aws_iam_role.irsa`.** The role trusts the
subject `system:serviceaccount:*:*`, which matches any service account in any
namespace. This is the role [10.03][p10-03] pins to one service account.

```bash
echo "trivy findings on aws_iam_role.irsa: $(jq '[.Results[]?.Misconfigurations[]? | select(.CauseMetadata.Resource == "aws_iam_role.irsa")] | length' trivy-weak.json)"
echo "checkov failed checks on aws_iam_role.irsa: $(jq '[.results.failed_checks[] | select(.resource == "aws_iam_role.irsa")] | length' checkov-weak.json)"
```

<!-- gate: output -->

```text
trivy findings on aws_iam_role.irsa: 0
checkov failed checks on aws_iam_role.irsa: 0

check ok: neither tool reports the wildcard service-account trust
```

Neither tool reports the role. A green scan here means the scanners have no
rule for a wildcard subject on this trust, not that the trust is safe. Parts 3
and 4 close the gap with a `terraform test` and a guardrail over the plan.

**Step 6: the scoped PassRole policy.** The controller's policy is rewritten
so that it passes one role, and only to one service. The `iam:PassedToService`
condition names the service principal the role may be passed to
([PassRole][aws-passrole]).

```hcl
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
```

```bash
echo "checkov failed checks: $(checkov -d fixed-policy --framework terraform --quiet --compact -o json 2>/dev/null | jq '.summary.failed')"
trivy config --quiet --format json fixed-policy | jq -r '.Results[]?.Misconfigurations[]? | "\(.ID) \(.Severity) \(.Title)"'
```

<!-- gate: output -->

```text
checkov failed checks: 0
AWS-0342 MEDIUM IAM Pass Role Filtering

check ok: Checkov passes the scoped PassRole policy
```

Checkov passes the scoped policy. Trivy still reports AWS-0342, because that
check fires on any policy that allows `iam:PassRole` and has no deny of it in
the same policy, and it reads neither `Resource` nor `Condition`
([rule source][trivy-0342]). A Trivy finding on a scoped policy is a prompt to
read the scope. It is not proof that the grant is wide.

**Step 7: SARIF from each tool.** Both scanners can write SARIF, the format a
code-scanning upload reads. The script writes the files and uploads nothing.

```bash
checkov -d weak --framework terraform --compact --quiet --skip-path .terraform -o sarif --output-file-path checkov-sarif >/dev/null 2>&1
trivy config --quiet --format sarif --skip-dirs .terraform --output trivy.sarif weak
echo "checkov: $(jq -r '.runs[0].tool.driver.name' checkov-sarif/results_sarif.sarif), $(jq '.runs[0].results | length' checkov-sarif/results_sarif.sarif) results"
echo "trivy: $(jq -r '.runs[0].tool.driver.name' trivy.sarif), $(jq '.runs[0].results | length' trivy.sarif) results"
```

<!-- gate: output -->

```text
checkov: Checkov, 29 results
trivy: Trivy, 14 results
```

The result counts equal the failed checks and findings above. The upload step
is in [Production notes](#production-notes).

**Step 8, deliberate: a gate on the weak fixture, which must fail.** Trivy
exits 1 when it finds a result at or above the severities you name. The
fixture has 9 HIGH findings, so the gate fails.

```bash
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --format json --skip-dirs .terraform weak | jq '[.Results[]?.Misconfigurations[]?] | length'
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform weak >/dev/null 2>&1; echo "trivy exit=$?"
```

<!-- gate: output -->

```text
9
trivy exit=1

check ok: the HIGH,CRITICAL gate fails the weak fixture
```

**Step 9: the module that fixes it.** The `mod` module, shown in full in
Part 3, is the weak fixture's bucket and role with the problems fixed. Where a
finding is accepted on purpose, it carries an inline Checkov skip inside the
resource, in the form `checkov:skip=<check_id>:<reason>` ([skip
syntax][checkov-skip]):

```hcl
resource "aws_s3_bucket" "this" {
  #checkov:skip=CKV_AWS_144:single-region artifact bucket, replication adds cost and no recovery objective needs it
  #checkov:skip=CKV_AWS_18:access logs go to the platform log bucket through the account baseline
  #checkov:skip=CKV2_AWS_61:artifacts are kept until the release is retired
  #checkov:skip=CKV2_AWS_62:no consumer reads bucket events
  bucket = var.name
  tags   = var.tags
}
```

The script runs Checkov twice, with the skip comments removed and with them,
then runs the Trivy gate on the module.

```bash
echo "without the skip comments:"
checkov -d mod-noskip --framework terraform --quiet --compact -o json 2>/dev/null | jq -r '.summary | "  passed \(.passed) failed \(.failed) skipped \(.skipped)"'
echo "with them:"
checkov -d mod --framework terraform --compact --skip-path .terraform -o json 2>/dev/null > checkov-mod.json
jq -r '.summary | "  passed \(.passed) failed \(.failed) skipped \(.skipped)"' checkov-mod.json
jq -r '.results.skipped_checks[] | "  \(.check_id) \(.check_result.suppress_comment)"' checkov-mod.json | sort
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform mod >/dev/null 2>&1; echo "trivy HIGH,CRITICAL gate on the module: exit=$?"
```

<!-- gate: output -->

```text
without the skip comments:
  passed 15 failed 4 skipped 0
with them:
  passed 15 failed 0 skipped 4
  CKV2_AWS_61 artifacts are kept until the release is retired
  CKV2_AWS_62 no consumer reads bucket events
  CKV_AWS_144 single-region artifact bucket, replication adds cost and no recovery objective needs it
  CKV_AWS_18 access logs go to the platform log bucket through the account baseline
trivy HIGH,CRITICAL gate on the module: exit=0

check ok: the skip comments carry four reasons and leave no failed check

check ok: the HIGH,CRITICAL gate passes the module
```

Checkov accepts a skip with no reason, since the reason is optional
([Checkov docs][checkov-skip]), so a reviewer has to insist on one. The
registry gate G5 in [05.09][p05-09] covers Trivy entries only. A Checkov skip
needs the same reason, owner and expiry by convention, and the lab's four
carry a reason but no owner or expiry. Add both when you copy the pattern.

### Part 2: tflint

tflint lints Terraform code. It is not a security scanner. Its `terraform`
ruleset runs with the `recommended` preset, which enables only the rules
marked Recommended ([rules][tflint-tf-rules]). The `aws` ruleset is pinned to
0.50.0 with an exact `version`, because tflint accepts no version constraint
([plugins][tflint-plugins]). The ruleset's deep checks need AWS credentials
and are off unless `deep_check = true`, which this config never sets
([configuration][tflint-aws-cfg]).

The file is `weak/.tflint.hcl`.

```hcl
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
```

**Step 10: install the ruleset, then lint.** It reports two issues: an unused
variable, which is a warning, and an instance type AWS does not offer, which
is an error.

```bash
(cd weak && tflint --init 2>&1 | grep -v '^$')
```

<!-- gate: output -->

```text
Installing "aws" plugin...
Installed "aws" (source: github.com/terraform-linters/tflint-ruleset-aws, version: 0.50.0)
```

```bash
(cd weak && tflint --format compact; echo "tflint exit=$?")
```

<!-- gate: output -->

```text
2 issue(s) found:

main.tf:29:1: Warning - variable "unused_region" is declared but not used (terraform_unused_declarations)
main.tf:26:19: Error - "t2.nope" is an invalid value as instance_type (aws_instance_invalid_type)
tflint exit=2

check ok: tflint reports two issues
```

### Which free scanner to pick

| Scanner | Use it for | Status |
|---|---|---|
| Trivy (the default) | The first pass over Terraform, Kubernetes and images | Run here. It also holds what was tfsec. |
| Checkov | IAM and graph checks, as in steps 2 to 6 | Run here. Output formats and flags: [CLI reference][checkov-cli]. |
| KICS | A third IaC scanner to compare against | Active, v2.2.3 released 2026-12-04 ([releases][kics]). Not run. |
| tfsec | Existing pipelines that still run it | Its README says "Tfsec is now part of Trivy" and gives no sunset date; last release 2025-05-02 ([repo][tfsec]). Not run. |
| Terrascan | Nothing new | Archived 2025-11-20 and "no longer maintained" ([repo][terrascan]). Not run. |

Use one scanner as the gate, as step 8 does, and a second for the checks the
first lacks, as steps 4 and 6 show. tflint covers the code and the provider
values, next to a security scanner and not in its place.

### Part 3: terraform test with a mock provider

Terraform's own test runner reads `.tftest.hcl` files next to a module. The
framework arrived in Terraform 1.6.0 and mocked providers in 1.7.0 ([test
docs][tf-tests]). The module under test creates an S3 bucket encrypted with a
KMS key, with a public access block and versioning, and an IAM role with a
permissions boundary and one pinned OIDC subject. Each variable has a
`validation` block, so a bad value is refused before anything is planned.

```hcl
# mod/main.tf (mod/versions.tf pins the same Terraform and AWS provider)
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
```

The test file sets `mock_provider "aws" {}`, which replaces the AWS provider
for the whole file, so no run makes an AWS call. It holds three `run` blocks,
and every one sets `command = plan`.

The file is `mod/tests/bucket.tftest.hcl`.

```hcl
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
```

`command = plan` matters. Each `run` block executes with `command = apply` by
default, and tests create real infrastructure by default. `command = plan`
tells Terraform not to create any ([test docs][tf-tests]). The `account_id` is
`000000000000`, a fake account, and no ARN in the lab names a real one.

**Step 11: run the three tests.** Initialise the module without a backend,
then test.

```bash
(cd mod && terraform init -backend=false -no-color 2>&1 | grep -E 'Installing|Installed|Terraform has been successfully initialized')
```

<!-- gate: output -->

```text
- Installing hashicorp/aws v6.75.0...
- Installed hashicorp/aws v6.75.0 (signed by HashiCorp)
Terraform has been successfully initialized!
```

```bash
(cd mod && terraform test -no-color; echo "exit=$?")
```

<!-- gate: output -->

```text
tests/bucket.tftest.hcl... in progress
  run "bucket_is_private_encrypted_and_versioned"... pass
  run "role_has_a_boundary_and_one_subject"... pass
  run "a_wildcard_subject_is_refused"... pass
tests/bucket.tftest.hcl... tearing down
tests/bucket.tftest.hcl... pass

Success! 3 passed, 0 failed.
exit=0
```

The third run is the one that closes step 5's blind spot. It sets
`oidc_subject` to a wildcard and passes only if Terraform refuses it
(`expect_failures`), so a pass proves the `validation` block on `oidc_subject`
works. Name only the variable you mean in `expect_failures`, so the run passes
for the reason you intend.

With `command = plan` there is no state to clean up. The directory should hold
only the module's own files.

```bash
(cd mod && ls; test -e terraform.tfstate && echo "state file present" || echo "no state file: nothing was created")
```

<!-- gate: output -->

```text
main.tf
tests
versions.tf
no state file: nothing was created
```

**Step 12, deliberate: a regression the test must catch.** The script copies
the module to `mod-regressed` and changes the bucket's encryption from
`aws:kms` to `AES256`. A test that passes on a weaker bucket has stopped
checking anything.

```bash
(cd mod-regressed && terraform init -backend=false -no-color >/dev/null 2>&1; terraform test -no-color; echo "exit=$?")
```

<!-- gate: output -->

```text
tests/bucket.tftest.hcl... in progress
  run "bucket_is_private_encrypted_and_versioned"... fail

Error: Test assertion failed

  on tests/bucket.tftest.hcl line 16, in run "bucket_is_private_encrypted_and_versioned":
  16:     condition     = [for r in aws_s3_bucket_server_side_encryption_configuration.this.rule : r.apply_server_side_encryption_by_default[0].sse_algorithm] == ["aws:kms"]
    ├────────────────
    │ Diff:
    │ --- actual
    │ +++ expected
    │   [
    │ -   "AES256"
    │ +   "aws:kms"
    │   ]


the bucket must use KMS encryption
  run "role_has_a_boundary_and_one_subject"... pass
  run "a_wildcard_subject_is_refused"... pass
tests/bucket.tftest.hcl... tearing down
tests/bucket.tftest.hcl... fail

Failure! 2 passed, 1 failed.
exit=1

check ok: the module's three test runs pass

check ok: the regressed module fails its test
```

The failure names the file and line, shows the diff, and prints the
assertion's message. Only the encryption run fails, so the suite exits 1 and
a pipeline fails the job.

The assertion loops over `rule` with a `for` expression because the `rule`
block of the encryption configuration is a set, which `[0]` cannot index. A
mock provider is not AWS: it still checks attribute formats, which is why the
module takes `account_id` and builds its ARNs. A plan-mode test sees only what
Terraform knows at plan time. A value the provider assigns at apply, such as
an ID, is unknown in a `command = plan` run, so checks on it need a run that
applies, and the lab deliberately has none.

### Part 4: an offline plan, read as JSON

A plan needs no account if the provider skips the calls that need one. The
weak fixture's provider block, shown in Part 1, sets fake keys and the three
`skip_*` flags, so Terraform plans it without contacting AWS. The script
copies the fixture to `weak-plan`, drops its tflint config, plans, and saves
the plan.

**Step 13: plan and save.**

```bash
(cd weak-plan && terraform init -backend=false -no-color 2>&1 | grep -E 'Installed|successfully initialized'
terraform plan -no-color -out=tfplan 2>&1 | grep -E '^Plan:|^Saved'
terraform show -json tfplan > plan.json)
```

<!-- gate: output -->

```text
- Installed hashicorp/aws v6.75.0 (signed by HashiCorp)
Terraform has been successfully initialized!
Plan: 7 to add, 0 to change, 0 to destroy.
```

`tfplan` and `plan.json` are on disk now. Terraform stores `sensitive` values
in both state and plan files, and "anyone who can access those files can
access your sensitive values" ([manage sensitive data][tf-sensitive]). Treat
both files like state: do not commit them or attach them to a ticket.

`plan.json` is the plan in a form a program can read ([JSON format][tf-json]).
Four parts of it matter here:

- `resource_changes` has one element per resource instance object, each with
  an `address` and a `change`.
- `change.actions` lists what Terraform will do, such as `create`, `update` or
  `delete`. A replacement lists both `delete` and `create`.
- `change.after` holds the values after the apply. Next to it,
  `after_unknown` marks every unknown leaf `true`, and `after_sensitive` marks
  every sensitive leaf `true`. Combine `after_sensitive` with `after` to avoid
  printing sensitive values.
- `action_reason` is optional extra context, so write a filter that works when
  it is absent. Part 5 uses it.

**Step 14: the plan by address.**

```bash
jq -r '.resource_changes[] | "\(.change.actions | join(",")) \(.address)"' weak-plan/plan.json | sort
```

<!-- gate: output -->

```text
create aws_ebs_volume.scratch
create aws_iam_policy.controller
create aws_iam_policy.wildcard
create aws_iam_role.irsa
create aws_instance.bastion
create aws_s3_bucket.artifacts
create aws_security_group.admin
```

Seven creates, one per address: a quick check that the plan holds what you
expect.

**Step 15, deliberate: a guardrail that must find violations.** `plan-guard.jq`
reads the saved plan's JSON and prints one line per violation: a role with no
permissions boundary, a role trust with a wildcard `sub`, and a policy that
allows `*`, `iam:*`, or `iam:PassRole` on `*`.

```jq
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
```

```bash
jq -r -f plan-guard.jq weak-plan/plan.json | sort
```

<!-- gate: output -->

```text
aws_iam_policy.controller: allows iam:PassRole,ec2:RunInstances on *
aws_iam_policy.wildcard: allows * on *
aws_iam_role.irsa: no permissions boundary
aws_iam_role.irsa: trust policy accepts a wildcard subject

check ok: the plan guardrail finds four violations, two of them on a role the scanners passed
```

Two of the four violations are on `aws_iam_role.irsa`, which both scanners
passed. The plan carries the values Terraform will write, so a rule over it
sees what the source text does not. The first two lines overlap findings
Checkov already makes, so the guardrail adds to the scanners and does not
replace them.

The filter reads only the `aws_iam_policy` and `aws_iam_role` resource types.
Inline role policies (`aws_iam_role_policy`), `aws_iam_user_policy`,
`aws_iam_group_policy` and the other policy resources need their own branch.
The `Action` test is a literal match on `*` and `iam:*`, not a pattern match, so
`iam:Pass*` or `s3:*` passes it.

The filter reads `change.after`. A policy whose JSON is unknown until apply is
`true` in `after_unknown` and is absent from `after`, so this filter has
nothing to read for it. Read `after_unknown` before you trust a clean result.

A jq filter is the smallest useful form of the rule. Conftest is the usual
next step, and [05.07][p05-07-ci] writes the same kind of rule in Rego against
plan JSON. Where the rule runs matters as much as how it is written: on the
saved plan, on every pull request, before anyone can apply it. The saved-plan
review flow is in [14.07][p14-07].

### Part 5: secrets out of state, moved and import blocks on kind

Part 5 looks inside Terraform state through the kubernetes provider. It runs
only when the context starts with `kind-`, and the recording's context was
`kind-bookstore`. Do not run it against a cluster you do not own. The script
creates `p10-07-app` and three Secrets with Terraform, makes
`p10-07-clickops` by hand, and later adopts it.

The script sets two random 36-character values in the shell, `pw_a` and
`pw_b`, and hands them to Terraform as `TF_VAR_db_password` and
`TF_VAR_db_password_eph`. It also exports `TF_VAR_kube_context` and
`TF_VAR_kube_config`, because `versions.tf` below declares both variables with
no default. If you run Part 5 by hand, export
`TF_VAR_kube_context="$(kubectl config current-context)"` and
`TF_VAR_kube_config="$HOME/.kube/config"` first. The context must start with
`kind-`. The commands below count how many lines of the plan
and the state contain each value.

```hcl
# k8s/versions.tf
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
```

The `main.tf` holds the namespace at `restricted` and three Secrets. The first
Secret takes its value as an ordinary argument. The second takes a write-only
argument, `data_wo`, fed by a variable marked `ephemeral = true`, which
Terraform leaves out of plan and state files entirely ([manage sensitive
data][tf-sensitive]). The third gets its token from an ephemeral
`random_password`, a value that exists only while the apply runs.
`data_wo_revision` is the counter that tells Terraform to send a new
write-only value: "Incrementing this integer value will cause Terraform to
update the write-only value" ([provider docs][k8s-secret]).

```hcl
# k8s/main.tf
variable "db_password" {
  type      = string
  sensitive = true
}

variable "db_password_eph" {
  type      = string
  sensitive = true
  ephemeral = true
}

resource "kubernetes_namespace_v1" "app" {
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
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data = {
    password = var.db_password
  }
}

# The same kind of secret as a write-only argument fed by an ephemeral variable.
resource "kubernetes_secret_v1" "write_only" {
  metadata {
    name      = "db-write-only"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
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
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data_wo = {
    token = ephemeral.random_password.api.result
  }
  data_wo_revision = 1
}
```

The Pod Security labels are the guide's baseline for a namespace
([Part 05 ch.02](../05-security/02-pod-security.md)). The namespace holds only
Secrets, so no Pod and no Pod-level baseline field applies.

**Step 1: init, plan to a saved file, read it as JSON.** The plan is saved so
that step 3 applies exactly the plan read here.

```bash
terraform init -no-color 2>&1 | grep -E 'Installing|Installed|successfully initialized'
terraform plan -no-color -out=tfplan 2>&1 | grep -E '^Plan:|^Saved'
terraform show -json tfplan > plan.json
```

<!-- gate: output -->

```text
- Installing hashicorp/random v3.9.1...
- Installed hashicorp/random v3.9.1 (signed by HashiCorp)
- Installing hashicorp/kubernetes v3.6.0...
- Installed hashicorp/kubernetes v3.6.0 (signed by HashiCorp)
Terraform has been successfully initialized!
Plan: 4 to add, 0 to change, 0 to destroy.
```

**Step 2: where the two values appear in the plan file.**

```bash
echo "lines holding the ordinary secret:    $(grep -c -F "$pw_a" plan.json)"
echo "lines holding the write-only secret:  $(grep -c -F "$pw_b" plan.json)"
jq -r '.resource_changes[] | select(.type == "kubernetes_secret_v1") | "\(.address) after_sensitive=\(.change.after_sensitive | tojson)"' plan.json
```

<!-- gate: output -->

```text
lines holding the ordinary secret:    1
lines holding the write-only secret:  0
kubernetes_secret_v1.generated after_sensitive={"binary_data":true,"data":true,"metadata":[{}]}
kubernetes_secret_v1.in_state after_sensitive={"binary_data":true,"data":true,"metadata":[{}]}
kubernetes_secret_v1.write_only after_sensitive={"binary_data":true,"data":true,"metadata":[{}]}
```

The ordinary value is on one line of the plan file and the write-only value
is on none. A `sensitive` marker flags a value so the CLI hides it. It does
not remove the value from the file.

**Step 3: apply the saved plan, then look in the state.**

```bash
terraform apply -no-color tfplan 2>&1 | grep -E '^Apply complete|Error'
terraform state pull > state.json
echo "lines holding the ordinary secret:    $(grep -c -F "$pw_a" state.json)"
echo "lines holding the write-only secret:  $(grep -c -F "$pw_b" state.json)"
```

<!-- gate: output -->

```text
Apply complete! Resources: 4 added, 0 changed, 0 destroyed.
lines holding the ordinary secret:    1
lines holding the write-only secret:  0
```

The state shows the same split. Local state is a plain file, so anyone who can
read it can read the ordinary value. Remote state is covered in [14.01][p14-01].
A write-only argument needs Terraform 1.11 or later, and Terraform does not
store it in state or plan files ([write-only][tf-wo]). Ephemeral blocks need
1.10 ([ephemeral][tf-ephemeral]).

**Step 4: the cluster still holds the values.** The generated token exists
only in the cluster, and the write-only Secret holds what was supplied.

```bash
gen=$(kubectl -n p10-07-app get secret api-generated -o jsonpath='{.data.token}' | base64 -d)
echo "generated token length in the cluster: ${#gen}"
echo "lines holding it in the state: $(grep -c -F "$gen" state.json)"
echo "write-only secret value in the cluster matches what was supplied: $([ "$(kubectl -n p10-07-app get secret db-write-only -o jsonpath='{.data.password}' | base64 -d)" = "$pw_b" ] && echo yes || echo no)"
```

<!-- gate: output -->

```text
generated token length in the cluster: 24
lines holding it in the state: 0
write-only secret value in the cluster matches what was supplied: yes
```

Keeping a value out of state does not keep it out of the cluster. The API
server stores the Secret object in etcd like any other Secret. Write-only
protects Terraform's files, not the cluster's storage. Encryption at rest is
in [05.04][p05-04], and delivering a Secret to a workload is in [11.05][p11-05].

**Step 5: what the state and the CLI record.**

```bash
jq -r '.resources[] | select(.type == "kubernetes_secret_v1") | .instances[0].attributes | "\(.metadata[0].name) data_keys=\((.data // {}) | keys | length) data_wo_in_state=\(.data_wo | tostring) revision=\(.data_wo_revision)"' state.json | sort
terraform show -no-color | grep -E '^# kubernetes_secret_v1|^ +(data|data_wo) +='
```

<!-- gate: output -->

```text
api-generated data_keys=0 data_wo_in_state=null revision=1
db-in-state data_keys=1 data_wo_in_state=null revision=null
db-write-only data_keys=0 data_wo_in_state=null revision=1
# kubernetes_secret_v1.generated:
    data_wo                        = (write-only attribute)
# kubernetes_secret_v1.in_state:
    data                           = (sensitive value)
    data_wo                        = (write-only attribute)
# kubernetes_secret_v1.write_only:
    data_wo                        = (write-only attribute)
```

`db-in-state` holds one `data` key in state. The write-only Secrets hold none,
and `data_wo` is null in state, with only the revision recorded.
`terraform show` prints `(sensitive value)` for that `data` and
`(write-only attribute)` for each `data_wo`, and those labels are all a reader
of the CLI sees.

**Step 5b: the Pod Security labels in the cluster and in the state.** The
namespace's labels come from code, so both places should agree.

```bash
kubectl get ns p10-07-app -o jsonpath='{.metadata.labels}'; echo
jq -c '.resources[] | select(.type == "kubernetes_namespace_v1") | .instances[0].attributes.metadata[0].labels' state.json
```

<!-- gate: output -->

```text
{"kubernetes.io/metadata.name":"p10-07-app","pod-security.kubernetes.io/audit":"restricted","pod-security.kubernetes.io/enforce":"restricted","pod-security.kubernetes.io/warn":"restricted"}
{"pod-security.kubernetes.io/audit":"restricted","pod-security.kubernetes.io/enforce":"restricted","pod-security.kubernetes.io/warn":"restricted"}
```

The cluster adds `kubernetes.io/metadata.name`, which the state does not list.
The three Pod Security labels are in both. The script then checks the four
claims above.

<!-- gate: output -->

```text
check ok: the ordinary secret is in the plan file

check ok: the ordinary secret is in the state

check ok: the write-only secret is not in the plan file

check ok: the write-only secret is not in the state
```

**Step 6, deliberate: rename the namespace with no `moved` block.** The script
rewrites `main.tf` with the resource called `bookstore` instead of `app`, so
the address changes from `kubernetes_namespace_v1.app` to
`kubernetes_namespace_v1.bookstore`. This step only plans. The plan is never
applied.

```bash
terraform plan -no-color -out=rename.tfplan 2>&1 | grep -E '^Plan:|will be destroyed|will be created'
terraform show -json rename.tfplan | jq -r '.resource_changes[] | select(.type == "kubernetes_namespace_v1") | "\(.address) \(.change.actions | join(",")) \(.action_reason // "")"' | sort
```

<!-- gate: output -->

```text
  # kubernetes_namespace_v1.app will be destroyed
  # kubernetes_namespace_v1.bookstore will be created
Plan: 1 to add, 0 to change, 1 to destroy.
kubernetes_namespace_v1.app delete delete_because_no_resource_config
kubernetes_namespace_v1.bookstore create 
```

Nothing tells Terraform the two addresses are one object, so it deletes the
old namespace and creates a new one. Deleting a namespace deletes what is in
it, and `action_reason` says why: the configuration has no resource at the old
address. This is the plan you must not apply.

**Step 7: the same rename with a `moved` block.** A `moved` block changes the
address of a resource in state, and Terraform does not destroy the resource
during the run ([moved block][tf-moved]).

```hcl
# k8s/moved.tf
moved {
  from = kubernetes_namespace_v1.app
  to   = kubernetes_namespace_v1.bookstore
}
```

```bash
terraform plan -no-color -out=moved.tfplan 2>&1 | grep -E '^Plan:|has moved|No changes'
terraform apply -no-color moved.tfplan 2>&1 | grep -E '^Apply complete|Error'
```

<!-- gate: output -->

```text
  # kubernetes_namespace_v1.app has moved to kubernetes_namespace_v1.bookstore
Plan: 0 to add, 0 to change, 0 to destroy.
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.

check ok: the namespace kept its UID across the rename
```

The plan is a move, with nothing to create or destroy, and the namespace's UID
is unchanged, so it is the same object in the cluster. The `moved` block
arrived in Terraform 1.1.

**Step 8: adopt a namespace made by hand, with an `import` block.** A
`p10-07-clickops` namespace is created and labelled with kubectl, then an
`import` block names it. The `import` block arrived in Terraform 1.5, and an
import is a plannable action ([1.5 changelog][tf-1-5]). Terraform then drafts
the resource with `-generate-config-out`, which is experimental, needs 1.5 or
later, and needs a path that does not exist yet ([generating
configuration][tf-generate]).

```hcl
# k8s/import.tf
import {
  to = kubernetes_namespace_v1.clickops
  id = "p10-07-clickops"
}
```

```bash
kubectl create namespace p10-07-clickops
kubectl label namespace p10-07-clickops pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

<!-- gate: output -->

```text
namespace/p10-07-clickops created
namespace/p10-07-clickops labeled
```

```bash
terraform plan -no-color -generate-config-out=generated.tf 2>&1 | grep -E '^Plan:|Error|Warning'
cat generated.tf
kubectl get ns p10-07-clickops --show-labels
```

<!-- gate: output -->

```text
Plan: 1 to import, 0 to add, 0 to change, 0 to destroy.
# __generated__ by Terraform
# Please review these resources and move them into your main configuration files.

# __generated__ by Terraform from "p10-07-clickops"
resource "kubernetes_namespace_v1" "clickops" {
  wait_for_default_service_account = false
  metadata {
    annotations   = null
    generate_name = null
    labels        = null
    name          = "p10-07-clickops"
  }
}
NAME              STATUS   AGE   LABELS
p10-07-clickops   Active   1s    kubernetes.io/metadata.name=p10-07-clickops,pod-security.kubernetes.io/audit=restricted,pod-security.kubernetes.io/enforce=restricted,pod-security.kubernetes.io/warn=restricted

check ok: the generated config records no labels although the cluster has the restricted label
```

The generated file is a draft and says so. It sets `labels = null`, although
the cluster namespace carries the three Pod Security labels. A reviewer who
reads only the draft never sees that the labels are missing from the code.

**Step 9: plan the import, apply it, and plan again.**

```bash
terraform plan -no-color -out=import.tfplan 2>&1 | grep -E '^Plan:|will be imported|No changes'
terraform apply -no-color import.tfplan 2>&1 | grep -E '^Apply complete|Error'
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->

```text
  # kubernetes_namespace_v1.clickops will be imported
Plan: 1 to import, 0 to add, 0 to change, 0 to destroy.
Apply complete! Resources: 1 imported, 0 added, 0 changed, 0 destroyed.
No changes. Your infrastructure matches the configuration.
plan exit=0

check ok: the imported namespace kept its UID
```

The import plans as one import and nothing else, and the plan after it is
clean. The clean plan hides the problem from step 8: the code says
`labels = null` and Terraform reports no change.

**Step 9b: put the labels in by hand, then plan.** The script overwrites
`generated.tf` with the resource below, and plans, applies and plans again.
The exit code is 2 for a plan with a change and 0 for none.

```hcl
# k8s/generated.tf, after the edit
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
```

```bash
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:|labels'; echo "plan exit=${PIPESTATUS[0]}"
terraform apply -no-color -auto-approve 2>&1 | grep -E '^Apply complete|Error'
terraform plan -no-color -detailed-exitcode 2>&1 | grep -E 'No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
kubectl get ns p10-07-clickops --show-labels
```

<!-- gate: output -->

```text
          + labels           = {
Plan: 0 to add, 1 to change, 0 to destroy.
plan exit=2
Apply complete! Resources: 0 added, 1 changed, 0 destroyed.
No changes. Your infrastructure matches the configuration.
plan exit=0
NAME              STATUS   AGE   LABELS
p10-07-clickops   Active   5s    kubernetes.io/metadata.name=p10-07-clickops,pod-security.kubernetes.io/audit=restricted,pod-security.kubernetes.io/enforce=restricted,pod-security.kubernetes.io/warn=restricted
```

Once the code names the labels, the plan has one change, the apply makes it,
and the next plan is clean. The label values were the same as the cluster's,
so a clean plan after the edit is the check that code and cluster agree.

**Rule: an import or refactor plan shows 0 to destroy and no replacement
before you apply it.** Step 6 breaks the rule, which is why it only planned.
Steps 7 and 9 meet it. The legacy `terraform import` command and
`terraform state mv` do the same job by hand, and [14.01][p14-01] covers them.

**Step 10: destroy what Terraform manages, and confirm nothing is left.**

```bash
terraform destroy -auto-approve -no-color 2>&1 | grep -E '^Destroy complete|Error'
kubectl delete ns p10-07-app p10-07-clickops --ignore-not-found --wait=true --timeout=120s
kubectl get ns --no-headers | grep -c p10-07 || true
```

<!-- gate: output -->

```text
Destroy complete! Resources: 5 destroyed.
0
```

Terraform destroyed five resources: the four from step 1 and the imported
namespace. The `kubectl delete` removes any lab namespace Terraform did not,
and `--ignore-not-found` lets it succeed when there is none. The final `0` is
the count of namespaces whose name still contains `p10-07`. The recording ends
with the script's summary.

<!-- gate: output -->

```text
checks failed: 0
```

### Cleanup

Step 10 is the cleanup for Part 5. The script also removes its whole working
directory on exit, which matters because `plan.json` and `state.json` hold the
ordinary secret's value, as steps 2 and 3 showed. If you run the steps by
hand, delete the saved plans, `plan.json`, `state.json` and `generated.tf`
with the run directory.

## Cited, not run

Nothing in this chapter ran on AWS, GCP or Azure. Each item below is cited
from its source and was not run, so treat it as documented behaviour to check
before you rely on it.

- **GitHub OIDC to GCP Workload Identity Federation.** No pool, provider,
  attribute condition or principalSet binding was created, because the lab has
  no GCP project. Sources: [Google's deployment-pipelines page][gcp-wif] and
  [GitHub's OIDC-to-GCP guide][gh-oidc-gcp].
- **GCP deny policies, organization policy constraints and `actAs`.** No deny
  policy was created, no constraint set, and no service account attached,
  because the lab has no GCP organization. Principal access boundary policies
  are not covered. Sources: [deny policies][gcp-deny], [restricting service
  accounts][gcp-sa-org] and [service account permissions][gcp-sa-perms].
- **A live IAM evaluation and the policy simulator.** No request was sent
  against an account. The evaluation order above is AWS's written logic, and
  the lab only tests that a boundary and one trust subject are present in the
  plan. Sources: [evaluation logic][aws-eval], [boundaries][aws-boundary] and
  [SCPs][aws-scp].
- **An SCP on a member account**, including the management-account and
  service-linked-role exemptions. It needs AWS Organizations. Source:
  [SCPs][aws-scp].
- **`iam:PassRole` escalation against a real account.** No controller passed a
  role to EC2. The lab scans the policy and its scoped fix. Source:
  [PassRole][aws-passrole].
- **IAM Access Analyzer custom policy checks** in CI. They need an AWS account
  and are charged per check. Source: [custom policy checks][aws-analyzer].
- **SARIF upload to GitHub code scanning.** The lab writes SARIF and uploads
  nothing. Private repositories need Code Security enabled. Source: [uploading
  a SARIF file][gh-sarif].
- **A `terraform test` run block with the default `command = apply`** against
  a real provider. It creates real infrastructure, so it was deliberately not
  run. Source: [test docs][tf-tests].
- **KICS, tfsec and Terrascan.** Status is cited and none was run:
  [KICS releases][kics], [tfsec][tfsec], [Terrascan][terrascan].
- **CSPM, CNAPP and CIEM products**, such as Defender for Cloud and Prowler
  run against an account. They are vocabulary only here. Sources: [Microsoft
  Learn][ms-defender] and [IBM][ibm-ciem]. The container services of each
  provider are in the next entry.
- **Provider security services**: GuardDuty, Security Hub CSPM, Inspector,
  Security Command Center, the GKE posture dashboard, Defender for Containers
  and Azure Policy for Kubernetes. No account and no cluster were used. Each
  row of the table under "Provider security services on EKS, GKE and AKS"
  is from the vendor pages cited in Further reading and from [14.13][p14-13]
  and [14.17][p14-17].
- **TerraGoat, CloudGoat and IAM Vulnerable**, the public attack-path
  repositories ([TerraGoat][terragoat], [CloudGoat][cloudgoat], [IAM
  Vulnerable][iam-vulnerable]). None was run. The lab's own weak fixture
  stands in for them.

## How it works under the hood

This section covers the account-side rules the lab's findings depend on. Each
is cited to AWS or Google documentation. The lab tested none of them against a
live account, so read them as documented behaviour.

### IAM evaluation order

Several policy layers can apply to one request, and the request has to pass
every layer that applies. AWS lists the order its enforcement code checks them
([evaluation order][aws-eval-order]):

1. **Explicit deny** in any policy. One match gives a final Deny.
2. **Resource control policies (RCPs)** must allow.
3. **SCPs** must allow. They limit every request by a principal in a member
   account ([boundaries][aws-boundary]).
4. **Resource-based policy.** Within one account, a grant that names the
   principal directly, as a role session ARN or an IAM user ARN, can allow the
   request even where the identity policy, boundary or session policy says
   nothing. A grant that names a role ARN is still capped by the boundary and
   the session policy.
5. **Identity-based policy** must allow.
6. **Permissions boundary** must allow.
7. **Session policy** must allow, when the principal is a session and one was
   passed.

The pairwise rules follow from that order. Identity and resource policies in
one account combine as a union, and an explicit deny in either overrides the
allow. The identity policy and the boundary give an intersection. The SCP sits
above both: it is an intersection with whatever the identity and resource
policies allow ([SCPs][aws-scp]).

Worked case, not a lab run. A role session in a member account has an
identity policy that allows `s3:*` and a boundary that allows only
`s3:GetObject`, and a bucket policy in the same account that names the role
session ARN and allows `s3:PutObject`. An SCP allows only `s3:GetObject` and
`s3:PutObject` for the account. A `s3:DeleteObject` call fails at step 3, the
SCP, before the other layers are read. A `s3:PutObject` call passes the SCP and
is allowed at step 4, because the resource policy names the session directly
and the boundary does not cap it. A `s3:GetObject` call is allowed through the
identity policy and the boundary. If the SCP dropped `s3:PutObject`, the same
bucket policy would no longer help: the SCP check comes first.

The consequence for scanning is direct. A scanner reads one policy file and
cannot see the boundary or the SCP above it, so a scan of one policy does not
settle what a role can do. Read the layers together.

### Permission boundaries as delegation

AWS describes a boundary as the thing that "sets the maximum permissions that
an identity-based policy can grant", and it "does not provide permissions on
its own" ([boundaries][aws-boundary]). A boundary is a ceiling and grants
nothing by itself.

Resource policies interact with it in a narrower way. In one account, a
resource-based policy that grants to a role ARN is limited by an implicit deny
in the role's boundary. One that grants to a role session ARN is not limited,
and neither is one that names an IAM user ARN. A boundary therefore does not
cap a grant that names a session ARN or a user ARN.

A boundary's best use is delegation: application teams create their own
roles, and the platform team caps what those roles can hold. AWS's pattern has
three parts:

- Allow the create and put-boundary actions only when
  `iam:PermissionsBoundary` equals one boundary policy ARN.
- Deny `iam:DeleteUserPermissionsBoundary`, so a delegated principal cannot
  remove a boundary from a user.
- Deny edits to the boundary policy itself, so the ceiling stays under the
  platform team's control.

AWS's example is written for users. The lab is about roles, so the matching
actions are an extension of the example here, not AWS's text: allow
`iam:CreateRole` and `iam:PutRolePermissionsBoundary` only with the
`iam:PermissionsBoundary` condition, and deny
`iam:DeleteRolePermissionsBoundary` the same way. Copy only the user action and
a delegated principal can still remove the boundary from a role.

The lab's code-time check for this is the test and the guardrail: the module's
second test run asserts the role carries a boundary, and `plan-guard.jq`
reports a role with none (step 15).

### SCP design

SCPs "do not grant permissions". They set the maximum available permissions
for IAM users and roles in member accounts ([SCPs][aws-scp]). Three facts
shape a design:

- SCPs affect only member accounts, and have no effect on the management
  account.
- SCPs do not affect service-linked roles.
- When a boundary and an SCP both apply, the boundary, the SCP and the
  identity policy must all allow the action.

Some rules follow:

- Do not detach `FullAWSAccess` without a replacement, or all actions from
  member accounts fail.
- AWS strongly recommends against attaching an SCP at the organization root
  without testing. Move accounts into a test OU one at a time or in small
  numbers, and check the effect first.
- Write down which accounts an SCP covers. A reader who assumes it covers
  everything is wrong about the management account.
- Keep SCPs as a ceiling and the grants in identity policies, where a reviewer
  reads them as grants.

The guide's worked SCP, a deny-list with one exempt apply role, is in
[14.05][p14-05]. This chapter does not repeat it.

### iam:PassRole as the Kubernetes-to-cloud pivot

`iam:PassRole` lets a principal hand a role to an AWS service. The principal
does not assume that role. The service attaches it to the new resource, and
the service checks that the caller holds `iam:PassRole`
([PassRole][aws-passrole]).

That is the pivot for Kubernetes. A controller or an IRSA role that may pass
any role can start an EC2 instance with a role stronger than its own, and the
instance is where the code runs. The node-provisioner case is in
[10.06][p10-06], and the node role and the IRSA trust are in [10.03][p10-03].

The lab shows both halves without a live account. Step 15 reports the
controller policy with `iam:PassRole` and `ec2:RunInstances` on `*`. Step 6
narrows it to one role ARN and, through `iam:PassedToService`, one service,
and Checkov passes it. Step 5 shows the other half of the pivot: a role whose
trust accepts any service account, which neither scanner reports. The
guardrail reports it, and so do the module's validation and test.

Three more points come from AWS's PassRole page:

- Filter `iam:PassRole` with the `Resource` element, and name one role.
- Do not control PassRole by tagging the role and using `ResourceTag`.
- PassRole is a permission, not an API call, so CloudTrail logs no PassRole
  event. The event for the call that creates or modifies the receiving
  resource shows the role that was passed, so review those events, for example
  `RunInstances` or `CreateFunction`, and read the policy text and the plan
  too ([PassRole in CloudTrail logs][aws-passrole-ct]).

Trivy's AWS-0342 still fires on the scoped policy because it reads neither
`Resource` nor `Condition`. Read that finding, then decide.

### The GCP side

This part is cited only, and nothing in it ran on GCP. The same ideas apply to
a service account on Google Cloud with different names.

- **`roles/iam.serviceAccountUser`** lets a principal attach a service account
  to a resource, and code on that resource "can get credentials for the
  attached service account", which is the `actAs` path. Google advises caution
  when granting it on a highly privileged service account ([service account
  permissions][gcp-sa-perms]).
- **Deny before allow.** IAM "always checks relevant deny policies before
  checking relevant allow policies", and deny policies are inherited down the
  resource hierarchy ([deny policies][gcp-deny]).
- **Organization policy.** `iam.disableServiceAccountKeyCreation` is enforced
  by default for organizations created on or after May 3, 2024.
  `constraints/iam.workloadIdentityPoolProviders` limits which external
  identity providers can federate, and by default all are allowed, so you set
  the list ([restricting service accounts][gcp-sa-org]).

Federation from GitHub Actions has its own choices ([Google][gcp-wif]):

- The issuer is the GitHub Actions token issuer, and you map at least
  `google.subject=assertion.sub`.
- Prefer the numeric `*_id` claims, because names such as the repository can be
  reclaimed.
- You must use an attribute condition that restricts access to tokens issued
  by your GitHub organization, because GitHub uses one issuer for all
  organizations. Without it, a token from any organization's workflow could be
  presented to the pool.
- Bind `roles/iam.workloadIdentityUser` to a `principalSet`.

GitHub's page adds that you must define at least one condition so that
untrusted repositories cannot request access tokens, and that the job needs
`permissions: id-token: write` ([GitHub][gh-oidc-gcp]). The AWS side of the
same pattern is in [14.07][p14-07].

The two clouds fail in the same place. A policy that looks narrow in one file
can be wide once every layer is added, and a trust that looks specific can
accept more subjects than intended. On AWS the extra layers are the boundary
and the SCP. On GCP they are deny policies, organization policy and the
attribute condition on the provider. When you review a change, ask four
questions in order. Which allow does it add? Is there a boundary or a deny
that caps it? Does an SCP or organization policy apply above it? Who can attach
it or federate into it? If the code cannot answer one of them, the change is
not ready to merge, whatever the scanner said.

### Where CSPM, CNAPP and CIEM fit

These four acronyms name market categories, not standards, so two vendors can
draw the lines differently. Gartner's glossary page returned HTTP 403 when
this chapter was checked, so no Gartner text is quoted. Use the terms to find
the right kind of tool, not as a checklist.

- **CSPM**, cloud security posture management, checks and improves the
  security posture of cloud resources ([Microsoft][ms-defender]).
- **CWPP**, cloud workload protection platform, defends workloads such as
  virtual machines, containers, storage, databases and serverless functions
  ([Microsoft][ms-defender]).
- **CNAPP**, cloud-native application protection platform, is the umbrella.
  Microsoft calls it "a unified solution that combines multiple cloud security
  tools". IBM describes it as bundling CSPM, CIEM, workload protection and
  vulnerability management ([IBM][ibm-ciem]).
- **CIEM**, cloud infrastructure entitlement management, helps enforce least
  privilege across multicloud environments. IBM puts the split this way: "CSPM
  protects the structure of the cloud; CIEM protects who can interact with
  that structure and how" ([IBM][ibm-ciem]).

A rule about one resource can be checked in a file before apply, in the live
account after it, or against the identities that can reach it. This chapter's
scanners and plan guardrail are the first place: they read code and run
before any apply. A CSPM is the same kind of rule run against the live
account, where it finds what was made by hand, what drifted, and what a
pipeline never saw. CIEM is the live version of the PassRole and wildcard
findings here: a scanner reports an `iam:PassRole` statement without knowing
who holds it, and the live question is which principal holds it and which
role it can pass. CloudTrail logs no PassRole event, but the event that creates
the resource, such as `RunInstances` or `CreateFunction`, names the role that
was passed. That finds a pass after it happened. A live check that reads the
policies finds who can pass a role before it does ([PassRole in CloudTrail
logs][aws-passrole-ct]).

The account baseline is in [14.17][p14-17], which cites Prowler. The runtime
chapters of Part 05 cover what runs. This chapter does not repeat either.

### Provider security services on EKS, GKE and AKS

The scanners in this chapter read code before apply. The CSPM text above says
a live check finds what the pipeline never saw. This part names the services
that each provider sells for the live side of a Kubernetes cluster. They fall
into four layers: a control-plane audit log, a node runtime sensor, posture
checks and admission. The vendor pages were read on 2026-12-21, not run. No
account was used and no cluster was created. Each vendor changed these
products in 2025 or 2026, so read the page again before a decision. The AWS
account baseline is in [14.17][p14-17]. The Falco, Tetragon and GuardDuty
runtime matrix is in [14.13][p14-13]. The table has an admission row only for
AKS. On EKS and GKE it lists no provider admission service, none was read, and
admission there is Gatekeeper or Kyverno from [05.07][p05-07].

Each row is one service. The cost column uses the unit that the page uses.

| Service | What it detects | Where findings go | Cost model | Overlap with Falco |
|---|---|---|---|---|
| GuardDuty EKS Protection | Analysis of the EKS audit log, through its own stream ([EKS Protection][aws-gd-eks]) | Console, API and EventBridge, kept 90 days ([findings][aws-gd-findings]) | 30-day trial, then billed per audit event analysed ([14.13][p14-13]); rate not read | Partial. Falco's `k8saudit` plugin reads audit events, and [14.13][p14-13] leaves it unwired on EKS |
| GuardDuty Runtime Monitoring | File access, process and network events, from the `aws-guardduty-agent` add-on ([Runtime Monitoring][aws-gd-rm]) | As the row above | Per vCPU; the rate is in [14.17][p14-17] | Same layer. Add-on CPU 200m to 1000m, memory 256 Mi to 1024 Mi ([EKS support][aws-gd-rm-eks]) |
| Security Hub CSPM with Config | Standards checks on AWS resources, which need Config recording ([Security Hub CSPM][aws-shub], [Config][aws-config]) | ASFF findings. The Security Hub that went GA on 2025-12-02 correlates them with GuardDuty and Inspector ([announcement][aws-shub-ga]) | 30-day trial; rates not read | None. The Config page lists AWS resources, not Kubernetes objects |
| Inspector | Vulnerabilities in ECR images, EC2 instances and Lambda functions ([Inspector][aws-inspector]) | Console, EventBridge and Security Hub CSPM, if enabled | Rates not read | None. The page lists no running Pods |
| SCC Event Threat Detection | Kubernetes rules over GKE Admin Activity and Data Access logs ([Event Threat Detection][gcp-etd]) | SCC, with export to Pub/Sub or BigQuery ([export][gcp-scc-export]) | Premium and Enterprise only ([tiers][gcp-scc-tiers]). Premium pay-as-you-go: $0.0071 per vCPU-hour of Compute Engine at project level and $0.0057 at organization level; GKE Standard worker nodes count under Compute Engine, Autopilot has its own rate. Or a subscription at 5% of projected annual Google Cloud spend, $15,000 minimum ([pricing][gcp-scc-pricing], read 2026-12-21, rates rechecked 2026-12-22) | Audit layer, as in the GuardDuty EKS Protection row. It reads logs, not nodes |
| SCC Container Threat Detection | Reverse shells and container escapes; added-binary detection is off by default ([overview][gcp-ctd-overview]) | SCC, and optionally Cloud Logging | Premium and Enterprise, on by default with them | Same layer. Runs `container-watcher` in `kube-system` ([use page][gcp-ctd-use]) |
| GKE configuration auditing | Workloads against a subset of the Pod Security Standards, and RBAC bindings to `system:anonymous`, `system:authenticated` or `system:unauthenticated` ([configuration scanning][gke-config]) | Console and Cloud Logging, and SCC when it is activated ([dashboard][gke-posture]) | No extra charge; Logging entries are billed | None. It runs on Google's infrastructure, not your nodes |
| Defender for Containers, control plane | Threat detection from the audit log, posture and image assessment, with no in-cluster component ([introduction][az-dfc-intro], [architecture][az-dfc-arch]) | Defender for Cloud and Defender XDR. Export to Log Analytics, Event Hubs or a SIEM ([continuous export][az-continuous-export]) | Per vCore of worker nodes: 0.00941 USD per vCore-hour in eastus, about $6.87 per vCore-month at 730 hours (SKU "Standard vCore", [Azure Retail Prices API][az-retail-api], read 2026-12-22). Image assessment is billed separately ([pricing][az-dfc-price]) | Audit layer, as above. It reads the audit log |
| Defender for Containers, sensor | Runtime threat detection from an eBPF DaemonSet ([architecture][az-dfc-arch]) | As the row above | As the row above | Same layer. Pods in `kube-system` with `SYS_ADMIN`, `SYS_RESOURCE` and `SYS_PTRACE`; limits cannot be set |
| Azure Policy for Kubernetes | Admission through Gatekeeper v3, with the effects audit, deny, disabled and mutate ([Policy for Kubernetes][az-policy-k8s]) | Azure Policy compliance, scanned every 15 minutes | No charge for Azure Policy on Azure resources. The AKS add-on is not named there ([pricing][az-policy-price]) | None. Same layer as Gatekeeper in [05.07][p05-07] |

**What the table does not tell you.** Four gaps matter more than the rows.

1. **The GCP posture picture changed.** Configuration auditing is not on
   Google's deprecation list ([deprecations][gke-posture-dep]). It is free,
   runs on Google's side and checks a subset of the Pod Security Standards
   ([dashboard][gke-posture], [configuration scanning][gke-config]). Both
   workload vulnerability scanning tiers are deprecated, removed on
   2025-07-31 and 2026-06-16. The deprecation page defers to the [removal
   page][gke-vuln-removal], which lists Artifact Analysis container scanning,
   SCC Artifact Registry vulnerability assessment and Vulnerability
   Assessment for Google Cloud (Preview, which covers GKE Standard nodes and
   Autopilot or Standard images even outside Artifact Registry). Their tiers
   and rates were not read from their own pages, so the table has no row for
   them. A dashboard with no vulnerability results is not evidence of a clean
   cluster. The
   dashboard's GKE threat detection was removed on 2025-03-31 and replaced by
   SCC. Security Health Analytics is disabled for new activations, and its
   [page][gcp-shas] points to [Compliance Manager][gcp-cm]. The dashboard as
   a whole has no release stage on its page, so write "not stated", never
   "GA". The Enterprise tier shuts down on 2027-05-21 ([tiers][gcp-scc-tiers]).

2. **Cost units mostly do not compare.** Each row uses its own unit: per
   vCPU for GuardDuty Runtime Monitoring ([14.17][p14-17]), per audit event
   for EKS Protection ([14.13][p14-13]), per vCPU-hour of Compute Engine for
   SCC Premium pay-as-you-go, per vCore of worker nodes for Defender, and no
   charge for GKE configuration auditing or Azure Policy. SCC Premium
   pay-as-you-go is a per-vCPU-hour unit (about $5.18 per vCPU-month at
   $0.0071 and 730 hours), so it can be compared with GuardDuty Runtime
   Monitoring. Only the SCC subscription is a percentage of spend, and it
   cannot be compared with a per-node unit. The Defender page does not say
   whether a vCore and a vCPU are the same unit. To compare a sensor, count
   the nodes and their vCPUs in your own cluster and apply the row's unit.
   Only GuardDuty EKS Protection bills the audit-log layer by event.
   Defender bills it per vCore of worker nodes, so those two rows differ even
   though both read the audit log.

3. **The GKE and AKS sensors run with elevated rights, and every sensor
   namespace needs a decision.** The lab cluster exempts `kube-system` from the `restricted`
   default, as [00.07][p00-07] sets it up. The [05.08][p05-08] lab
   transcript (`evidence/05-08.txt`) shows, in its first recording, that
   the only DaemonSets in `kube-system` are `kindnet` and `kube-proxy`
   (the `kubectl -n kube-system get daemonset` step). The Falco render that
   follows (the `grep -c 'privileged: true'` and `grep -A5 'capabilities:'`
   steps) has no `privileged: true` (its count is 0), and it adds the
   capabilities `BPF`, `SYS_RESOURCE`, `PERFMON` and `SYS_PTRACE`. Set
   against that, the Container Threat Detection watcher is labelled
   privileged, uses `hostNetwork` and runs in `kube-system`
   ([use page][gcp-ctd-use]). The Defender collector adds `SYS_ADMIN`,
   `SYS_RESOURCE` and `SYS_PTRACE` in `kube-system`
   ([architecture][az-dfc-arch]). The GuardDuty agent on EKS is the
   DaemonSet `aws-guardduty-agent` in the `amazon-guardduty` namespace
   ([coverage page][aws-gd-rm-cov]). No AWS page read states the agent's
   securityContext. Read the rendered add-on and the namespace's Pod Security
   level (`kubectl -n amazon-guardduty get ds aws-guardduty-agent -o yaml`)
   before deciding whether it needs an exception. The Google and Microsoft
   sensors are exceptions the registry must record. The AWS agent is one if
   its securityContext or its namespace's level says so. Record each with a
   reason and an expiry ([05.09][p05-09]), as [05.08][p05-08] does for
   Falco's namespace, and name the owner under "Who approves an exception"
   in 05.09. The registry holds namespaces labelled above `restricted`, and
   it has no entry type for a DaemonSet. For `kube-system` and any namespace
   the cluster config exempts, the exemption itself is the exception to
   record, not a namespace label. The same transcript shows two Falco rules firing:
   "Terminal shell in container" and "Read sensitive file untrusted". A
   provider sensor has its own rule set, and that rule set decides what
   fires. No page read gives a supported way to run a cloud sensor beside
   Falco. Google says other installed tools "can impair the performance of
   Container Threat Detection and cause it to malfunction", and recommends
   that you not have any other security detection tools in a cluster that
   Container Threat Detection already protects
   ([overview][gcp-ctd-overview]). Choosing both is therefore a decision to
   record and test, not a default. Test the pair on a non-production node
   pool first.

4. **Where each layer stops.** The EKS-support page says Runtime
   Monitoring supports EC2 nodes and EKS Auto Mode, and does not support
   Fargate or Hybrid Nodes ([EKS support][aws-gd-rm-eks]). The node OS that Container Threat
   Detection lists is Container-Optimized OS or Ubuntu, each with a minimum
   GKE version ([use page][gcp-ctd-use]). Defender reaches EKS and GKE
   through a cloud connector and Azure Arc, with its sensor as an Arc
   extension ([deployment][az-dfc-deploy]). Azure Policy for Kubernetes
   supports Arc-enabled clusters through an Arc extension
   ([Policy for Kubernetes][az-policy-k8s]). Defender connects EKS and GKE
   clusters to Arc. The Defender architecture page lists the Azure Policy pod
   as an Arc extension on EKS and GKE ([architecture][az-dfc-arch]); the
   Policy page itself does not name them, so test it before relying on it. The built-in pod security
   baseline initiative is assigned with effect audit, so blocking needs the
   effect changed to deny ([Policy on AKS][az-policy-aks]), and the
   recommended exclusions include `kube-system`. The file-monitoring
   detectors in Container Threat Detection, such as Added Binary Executed
   and Added Library Loaded, are off by default, because of the performance
   cost on workloads with heavy file I/O ([overview][gcp-ctd-overview]).
   GKE operations are in [10.11](11-gke-for-eks-engineers.md), and AKS
   operations are in [10.12][p10-12].

The review questions in "The GCP side" ask which allow applies, what caps it,
what applies above it, and who can attach it. Add one more for live services:
which layer of the table would have seen this, and is it on in that account
and Region? A layer that is off in one Region sees nothing there. The sources
and their dates are in the Cited, not run section above.

## Production notes

The lab runs each tool once, on one machine, against a fixture. These are the
gaps between that and a pipeline you can trust.

> **In production:** Pin Checkov with a hashed lockfile. The lab pins only the
> wheel, by checking its SHA-256, and Checkov's dependencies resolve from PyPI
> unpinned. A wheel pin fixes one file. List every transitive dependency in a
> requirements file with a `--hash` for each, and install it with
> `pip install --require-hashes`, which requires hashes for all requirements
> and all dependencies ([pip hash-checking][pip-hashes]). A new Checkov release
> then changes the scanner only when someone edits the file.

> **In production:** Record the Trivy check bundle as well as the binary.
> Trivy publishes its misconfiguration checks as a bundle separate from the
> binary, you can point at another one with `--checks-bundle-repository`, and
> it falls back to the embedded checks if the pull fails ([Trivy
> docs][trivy-db]). AWS-0057 carries `deprecated: true`, so what a scan reports
> depends on the checks it ran, not only on your code. The lab records the
> Trivy version and not the bundle. Record both in the job output, so a changed
> result can be traced. The guide pins Trivy 0.76.1, and 0.77.0 was the latest
> release when this was checked ([releases][trivy-latest]).

> **In production:** Upload SARIF only where code scanning is enabled. The
> upload uses the `upload-sarif` action of `github/codeql-action`, the job
> needs `security-events: write`, and a private repository needs GitHub Code
> Security enabled first ([upload guide][gh-sarif]). The lab proves the format,
> not the destination. Pin the action by commit SHA, as the guide pins its
> actions.

> **In production:** Access Analyzer custom policy checks are charged per
> check: "A charge is associated with each check for new access". The CLI
> commands are `check-no-new-access`, `check-access-not-granted` and
> `check-no-public-access` ([custom policy checks][aws-analyzer]). Put them in
> a pipeline stage you chose on purpose, with a cost you accepted. They need an
> AWS account, so they were not run here.

> **In production:** One default tool per job, so each finding has one owner.
> Trivy is the default, and Checkov is added in the job where its IAM checks
> matter. Two tools share that job in this chapter on purpose: on the wildcard
> policy document Trivy reported nothing and Checkov reported 9 failed checks,
> and on the scoped PassRole policy the roles reversed. They are worth the cost
> only while each covers a gap the other has, and the output names which tool
> owns each rule.

> **In production:** A plan file and a state file are secrets. In the lab, a
> sensitive variable's value was on one line of the plan JSON and one line of
> the state, and a write-only value was on none. Treat `tfplan` and `plan.json`
> as credentials: keep them out of public artifacts and git, and limit who can
> download them. The write-only pattern in the Quick Reference keeps a value
> out of both. The pull-request flow that applies saved plans, including
> Atlantis, stays in [14.07][p14-07].

## Quick Reference

Secure forms only. The commands are adapted from the lab, with the lab's
fixture names replaced by placeholders. Run them from a Terraform directory.

Scan with Trivy and fail on HIGH or CRITICAL:

```bash
trivy config --quiet --severity HIGH,CRITICAL --exit-code 1 --skip-dirs .terraform <dir>
```

Scan the same tree with Checkov. A failed check exits non-zero because
`--soft-fail` is not set:

```bash
checkov -d <dir> --framework terraform --compact --quiet --skip-path .terraform
```

Test a module with no account, then read a plan as JSON. Treat the plan files
as secrets:

```bash
(cd <module> && terraform test -no-color; echo "exit=$?")
terraform plan -no-color -out=tfplan
terraform show -json tfplan > plan.json
jq -r -f plan-guard.jq plan.json | sort
```

A write-only secret. The value comes from an ephemeral variable, so neither
the state nor the plan holds it. Raise `data_wo_revision` to send a new value.
It needs Terraform 1.11 or later ([write-only][tf-wo]):

```hcl
variable "db_password_eph" {
  type      = string
  sensitive = true
  ephemeral = true
}

resource "kubernetes_secret_v1" "write_only" {
  metadata {
    name      = "db-write-only"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data_wo = {
    password = var.db_password_eph
  }
  data_wo_revision = 1
}
```

A `moved` block renames a resource in state without destroying it. Confirm the
plan says 0 to destroy before you apply:

```hcl
moved {
  from = kubernetes_namespace_v1.app
  to   = kubernetes_namespace_v1.bookstore
}
```

An `import` block adopts an object that exists already. Review any generated
configuration before you commit it, because the lab's draft had
`labels = null` while the live namespace carried its Pod Security labels:

```hcl
import {
  to = kubernetes_namespace_v1.clickops
  id = "p10-07-clickops"
}
```

A validation that refuses a wildcard OIDC subject, so it never reaches the
trust policy:

```hcl
variable "oidc_subject" {
  type        = string
  description = "Exactly one service account: system:serviceaccount:NAMESPACE:NAME."
  validation {
    condition     = !strcontains(var.oidc_subject, "*")
    error_message = "oidc_subject must name one service account, with no wildcard."
  }
}
```

The review checklist for an infrastructure change:

- [ ] A refactor plan shows 0 destroy and 0 replace.
- [ ] No sensitive value appears in the plan JSON.
- [ ] Every role carries a permissions boundary.
- [ ] `iam:PassRole` is scoped to one role and one service.
- [ ] No trust policy accepts a wildcard subject.
- [ ] Every skip carries a reason, an owner and an expiry.
- [ ] Each runtime sensor namespace has a recorded exception with a reason,
  an expiry and a named owner.
- [ ] Each provider detection service has a destination for its findings and
  an owner.

List the DaemonSets in every namespace. A managed sensor is listed too, so
each name and its namespace needs a decision: an exception to record, or a
note that its Pod Security level already admits it.

```bash
kubectl -n kube-system get daemonset -o name
kubectl get daemonset -A -o name
```

In `kube-system` the [05.08][p05-08] transcript shows only
`daemonset.apps/kindnet` and `daemonset.apps/kube-proxy` on the lab kind
cluster. The second command lists every namespace; run it on a cloud cluster.
A cloud sensor appears in that list: `container-watcher` on GKE,
`microsoft-defender-collector-ds` on AKS and `aws-guardduty-agent` on EKS.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **Trivy reported nothing on the wildcard policy, and Checkov reported nine
   findings on the same document. Why do they differ, and what do you do about
   it?**
    <details><summary>Show answer</summary>

    Trivy's wildcard check, AWS-0057, carries `deprecated: true` in its
    metadata, so it does not fire. Checkov has its own wildcard checks, and in
    the lab it failed nine on the wildcard document, among them CKV_AWS_1,
    CKV_AWS_49 and CKV_AWS_110.

    The gap runs the other way on PassRole. Trivy's AWS-0342 fires on any policy
    that allows `iam:PassRole` with no deny of it in the same policy, and it
    reads neither `Resource` nor `Condition`. It still fired after the policy
    was scoped to one role and `iam:PassedToService`, while Checkov reported
    zero failures on the scoped policy.

    Run both and gate on one. Which one is a team decision, and the reason goes
    in the pipeline's notes. A silent check has not passed, and a finding that
    survives scoping is a judgement for the reviewer, not a reason to drop the
    scanner.

    </details>

2. **Neither scanner flagged the trust policy on `aws_iam_role.irsa`, which
   accepts `StringLike` on `system:serviceaccount:*:*`. What catches it?**
    <details><summary>Show answer</summary>

    Two checks in the lab did. A variable validation, exercised with
    `expect_failures` in a `terraform test` file, refuses a wildcard subject
    before any plan is written. A jq guardrail over the plan JSON reads the trust
    document as the plan will apply it. Neither is a scanner rule, so neither
    depends on a scanner's rule set.

    The fix is to pin the subject to one namespace and one ServiceAccount, as
    [10.03][p10-03] shows.

    </details>

3. **Why does the lab's test set `command = plan`? What does the default do,
   and what can a plan-only test not prove?**
    <details><summary>Show answer</summary>

    Each `run` block defaults to `command = apply`, and tests create real
    infrastructure by default. `command = plan` tells Terraform not to create
    any. The lab used a mock provider as well, so it needed no account. It
    reported 3 passed and left no state file.

    A mock is not AWS, and it still checks attribute formats. A plan-only test
    cannot prove that IAM accepts the policy at apply time, that a value known
    only after apply comes out as the test assumes, or what the policy allows
    once a workload assumes the role.

    </details>

4. **A sensitive variable's value was on 1 line of the plan JSON and 1 line of
   the state. The write-only value was on 0 lines of each. Is the secret now
   safe?**
    <details><summary>Show answer</summary>

    Not by that alone. A write-only argument keeps the value out of the state
    and plan files, which is what the lab measured, and it needs Terraform 1.11
    or later. The value still reaches the target: the generated token had 0
    lines in the state and 24 characters in the cluster, and the write-only
    Secret in the cluster held the value that was supplied. `terraform show`
    printed `(write-only attribute)` for `data_wo`.

    A Kubernetes Secret is stored in etcd. The value left Terraform's files and
    not the cluster's storage. Whether etcd is safe depends on encryption at
    rest and on who can read Secrets, covered in [05.04][p05-04] and
    [11.05][p11-05].

    </details>

5. **A resource was renamed in code with no `moved` block, and the plan says 1
   to add and 1 to destroy. What do you do before `apply`, and what did the
   import's generated `labels = null` hide?**
    <details><summary>Show answer</summary>

    A plan that destroys something you meant to keep is a stop. Add a `moved`
    block from the old address to the new one and plan again. Without the block
    the lab plan read "Plan: 1 to add, 0 to change, 1 to destroy", with
    `action_reason` set to `delete_because_no_resource_config`. With it the plan
    read "Plan: 0 to add, 0 to change, 0 to destroy" and "has moved to", and the
    namespace UID did not change.

    The generated resource had `labels = null`, although the cluster namespace
    carried the three Pod Security labels, and the plan after the import still
    said "No changes". A reviewer who reads only the draft never sees that the
    baseline labels are missing from the code. Adding them by hand gave "0 to
    add, 1 to change", and after the apply "No changes". Treat generated
    configuration as a draft and compare it with the live object.

    </details>

6. **A role has a permissions boundary that allows `s3:*` and an identity
   policy that allows `iam:CreateUser`. What can it do? Does an SCP help in the
   management account?**
    <details><summary>Show answer</summary>

    Nothing in this pair. The effective permissions are the intersection of the
    identity policy and the boundary. `iam:CreateUser` is outside the boundary,
    so it is denied, and `s3:*` is allowed by the boundary but not granted by
    the identity policy, so it is denied too. A boundary grants nothing by
    itself.

    An SCP does not help in the management account: SCPs affect only member
    accounts. Where you delegate role creation, allow the create and
    put-boundary actions only with `iam:PermissionsBoundary` equal to one
    boundary policy's ARN, and deny `iam:DeleteRolePermissionsBoundary` (that
    role action extends AWS's user-only example).

    </details>

7. **Why does a GCP Workload Identity Federation pool for GitHub need an
   attribute condition?**
    <details><summary>Show answer</summary>

    GitHub uses one token issuer for all organizations. Without a condition, a
    token from any organization's repository could be exchanged at the pool.
    Google's page says you must use an attribute condition that restricts access
    to tokens issued by your GitHub organization, and GitHub's page says you must
    define at least one condition so that untrusted repositories cannot request
    access tokens. This was cited, not run.

    </details>

8. **The GKE security posture dashboard has shown no vulnerability
   results for a cluster since mid-2026. Is the cluster clean?**
    <details><summary>Show answer</summary>

    No. The dashboard cannot show that the cluster is clean. Workload
    vulnerability scanning was deprecated in both tiers, with removal on
    2025-07-31 and 2026-06-16 ([deprecations][gke-posture-dep]). The
    deprecation page defers to the [removal page][gke-vuln-removal], which
    lists Artifact Analysis container scanning, SCC Artifact Registry
    vulnerability assessment and Vulnerability Assessment for Google Cloud
    (Preview). Configuration auditing is not on that list, and it still
    reports ([configuration scanning][gke-config]). Use one of those three,
    scan images in CI, or use the Trivy Operator in [05.08][p05-08]. This was
    cited, not run.

    </details>

9. **A runtime sensor from the cloud and Falco run on the same node pool.
   What must be written down before it ships, and what does no page tell
   you?**
    <details><summary>Show answer</summary>

    Write down the sensor's namespace, its capabilities and a decision about
    it: a recorded exception with a reason, an expiry and a named owner, as in
    gap 3 above. No AWS page read states the GuardDuty agent's securityContext,
    so read the rendered add-on first. No page read says that the sensors are
    supported together. Google says other tools "can impair the performance of
    Container Threat Detection and cause it to malfunction"
    ([overview][gcp-ctd-overview]), so test the pair on a non-production node
    pool first. This was cited, not run.

    </details>

## Further reading

Cited upstream, checked 2026-12-11. The AWS, GCP and Azure items were cited,
not run. The provider security services at the end of the list were checked
2026-12-21.

- Brikman, *Terraform: Up and Running*, 3rd edition (O'Reilly, 2022), for the
  state, module and plan/apply model this chapter assumes. It predates
  `terraform test`, ephemeral values and write-only arguments, so use the
  Terraform pages below for those.
- [Terraform tests][tf-tests]: `command` and `expect_failures`.
- [Write-only arguments][tf-wo].
- [Managing sensitive data][tf-sensitive]: the three ways to keep a value out
  of state and plan files.
- [Ephemeral blocks][tf-ephemeral].
- [Import and `-generate-config-out`][tf-generate].
- [`moved` blocks][tf-moved].
- [JSON output format][tf-json]: `resource_changes`, `after_sensitive`,
  `action_reason`.
- [Trivy AWS-0342][trivy-0342] and [Trivy AWS-0057][trivy-0057].
- [tfsec][tfsec] and [Terrascan][terrascan].
- [Checkov CLI reference][checkov-cli] and [Checkov skips][checkov-skip].
- [tflint plugins][tflint-plugins] and [tflint-ruleset-aws
  configuration][tflint-aws-cfg].
- [AWS policy evaluation logic][aws-eval], [permissions
  boundaries][aws-boundary], [PassRole][aws-passrole] and [service control
  policies][aws-scp].
- [IAM Access Analyzer custom policy checks][aws-analyzer].
- [GCP Workload Identity Federation with deployment pipelines][gcp-wif],
  [deny policies][gcp-deny] and [organization policy for service
  accounts][gcp-sa-org].
- [GitHub OIDC with Google Cloud][gh-oidc-gcp].
- [Microsoft Learn on Defender for Cloud][ms-defender] and [IBM on
  CIEM][ibm-ciem].
- Google Cloud Security Command Center: [service tiers][gcp-scc-tiers],
  [pricing][gcp-scc-pricing], [Container Threat Detection][gcp-ctd-overview]
  and its [use page][gcp-ctd-use], [Event Threat Detection][gcp-etd],
  [findings export][gcp-scc-export], [Security Health
  Analytics][gcp-shas] and [Compliance Manager][gcp-cm].
- GKE: the [security posture dashboard][gke-posture], its [deprecation
  schedule][gke-posture-dep], [vulnerability scanning
  removal][gke-vuln-removal] and [configuration scanning][gke-config].
- Azure: [Defender for Containers][az-dfc-intro], its
  [architecture][az-dfc-arch], [deployment][az-dfc-deploy] and
  [pricing][az-dfc-price], and [continuous export][az-continuous-export];
  [Azure Policy for Kubernetes][az-policy-k8s], [Azure Policy on
  AKS][az-policy-aks], [Azure Policy pricing][az-policy-price] and the [Azure
  Retail Prices API][az-retail-api].
- AWS: [GuardDuty EKS Protection][aws-gd-eks], [Runtime Monitoring][aws-gd-rm]
  its [EKS support][aws-gd-rm-eks] and [coverage][aws-gd-rm-cov] pages,
  [GuardDuty findings][aws-gd-findings],
  [Security Hub CSPM][aws-shub], the [Security Hub
  announcement][aws-shub-ga], [Inspector][aws-inspector] and
  [Config][aws-config].

[p00-07]: ../00-foundations/07-local-cluster-setup.md
[p10-02]: 02-provisioning-and-iac.md
[p10-03]: 03-cloud-identity.md
[p10-06]: 06-node-autoscaling-cost-multicloud.md
[p10-12]: 12-aks-for-eks-engineers.md
[p05-04]: ../05-security/04-secrets-and-cluster-hardening.md
[p05-07]: ../05-security/07-admission-control-and-policy-as-code.md
[p05-07-ci]: ../05-security/07-admission-control-and-policy-as-code.md#shift-left-the-same-rules-in-ci
[p05-08]: ../05-security/08-audit-detection-and-incident-response.md
[p05-09]: ../05-security/09-running-security-on-a-platform-team.md
[p11-05]: ../11-advanced-production-patterns/05-secrets-at-scale.md
[p14-01]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[p14-05]: ../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md
[p14-07]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[p14-13]: ../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md
[p14-17]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[actions-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48677652989
[pypi]: https://pypi.org/pypi/checkov/3.4.14/json
[pip-hashes]: https://pip.pypa.io/en/stable/topics/secure-installs/
[trivy-0057]: https://github.com/aquasecurity/trivy-checks/blob/main/checks/cloud/aws/iam/no_policy_wildcards.rego
[trivy-0342]: https://github.com/aquasecurity/trivy-checks/blob/main/checks/cloud/aws/iam/filter_iam_pass_role.rego
[trivy-db]: https://trivy.dev/latest/docs/configuration/db/
[trivy-latest]: https://api.github.com/repos/aquasecurity/trivy/releases/latest
[checkov-cli]: https://www.checkov.io/2.Basics/CLI%20Command%20Reference.html
[checkov-skip]: https://www.checkov.io/2.Basics/Suppressing%20and%20Skipping%20Policies.html
[tflint-plugins]: https://github.com/terraform-linters/tflint/blob/master/docs/user-guide/plugins.md
[tflint-tf-rules]: https://github.com/terraform-linters/tflint-ruleset-terraform/blob/main/docs/rules/README.md
[tflint-aws-cfg]: https://github.com/terraform-linters/tflint-ruleset-aws/blob/master/docs/configuration.md
[kics]: https://github.com/Checkmarx/kics/releases
[tfsec]: https://github.com/aquasecurity/tfsec
[terrascan]: https://github.com/tenable/terrascan
[terragoat]: https://github.com/bridgecrewio/terragoat
[cloudgoat]: https://github.com/RhinoSecurityLabs/cloudgoat
[iam-vulnerable]: https://github.com/BishopFox/iam-vulnerable
[tf-tests]: https://developer.hashicorp.com/terraform/language/tests
[tf-wo]: https://developer.hashicorp.com/terraform/language/manage-sensitive-data/write-only
[tf-sensitive]: https://developer.hashicorp.com/terraform/language/manage-sensitive-data
[tf-ephemeral]: https://developer.hashicorp.com/terraform/language/block/ephemeral
[tf-generate]: https://developer.hashicorp.com/terraform/language/import/generating-configuration
[tf-moved]: https://developer.hashicorp.com/terraform/language/block/moved
[tf-1-5]: https://raw.githubusercontent.com/hashicorp/terraform/v1.5/CHANGELOG.md
[tf-json]: https://developer.hashicorp.com/terraform/internals/json-format
[k8s-secret]: https://raw.githubusercontent.com/hashicorp/terraform-provider-kubernetes/main/docs/resources/secret_v1.md
[aws-eval]: https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html
[aws-eval-order]: https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic_policy-eval-denyallow.html
[aws-passrole-ct]: https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html#id_roles_use_passrole-cloudtrail
[aws-boundary]: https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html
[aws-passrole]: https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_passrole.html
[aws-scp]: https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html
[aws-analyzer]: https://docs.aws.amazon.com/IAM/latest/UserGuide/access-analyzer-custom-policy-checks.html
[gcp-wif]: https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines
[gcp-deny]: https://docs.cloud.google.com/iam/docs/deny-overview
[gcp-sa-org]: https://docs.cloud.google.com/resource-manager/docs/organization-policy/restricting-service-accounts
[gcp-sa-perms]: https://docs.cloud.google.com/iam/docs/service-account-permissions
[gh-oidc-gcp]: https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-google-cloud-platform
[gh-sarif]: https://docs.github.com/en/code-security/code-scanning/integrating-with-code-scanning/uploading-a-sarif-file-to-github
[ms-defender]: https://learn.microsoft.com/en-us/azure/defender-for-cloud/defender-for-cloud-introduction
[ibm-ciem]: https://www.ibm.com/think/topics/ciem
[gcp-scc-tiers]: https://docs.cloud.google.com/security-command-center/docs/service-tiers
[gcp-scc-pricing]: https://cloud.google.com/security-command-center/pricing
[gcp-ctd-overview]: https://docs.cloud.google.com/security-command-center/docs/concepts-container-threat-detection-overview
[gcp-ctd-use]: https://docs.cloud.google.com/security-command-center/docs/how-to-use-container-threat-detection
[gcp-etd]: https://docs.cloud.google.com/security-command-center/docs/concepts-event-threat-detection-overview
[gcp-cm]: https://docs.cloud.google.com/security-command-center/docs/compliance-manager-overview
[gcp-scc-export]: https://docs.cloud.google.com/security-command-center/docs/how-to-export-data
[gcp-shas]: https://docs.cloud.google.com/security-command-center/docs/concepts-security-health-analytics
[gke-posture]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-security-posture-dashboard
[gke-posture-dep]: https://docs.cloud.google.com/kubernetes-engine/docs/deprecations/posture-management-deprecation
[gke-config]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-configuration-scanning
[gke-vuln-removal]: https://docs.cloud.google.com/kubernetes-engine/docs/deprecations/vulnerability-scanning-gkee
[az-dfc-intro]: https://learn.microsoft.com/en-us/azure/defender-for-cloud/defender-for-containers-introduction
[az-dfc-arch]: https://learn.microsoft.com/en-us/azure/defender-for-cloud/defender-for-containers-architecture
[az-dfc-deploy]: https://learn.microsoft.com/en-us/azure/defender-for-cloud/defender-for-containers-deployment-overview
[az-dfc-price]: https://azure.microsoft.com/en-us/pricing/details/defender-for-cloud/
[az-continuous-export]: https://learn.microsoft.com/en-us/azure/defender-for-cloud/continuous-export
[az-policy-k8s]: https://learn.microsoft.com/en-us/azure/governance/policy/concepts/policy-for-kubernetes
[az-policy-aks]: https://learn.microsoft.com/en-us/azure/aks/use-azure-policy
[az-policy-price]: https://azure.microsoft.com/en-us/pricing/details/azure-policy/
[az-retail-api]: https://prices.azure.com/api/retail/prices?$filter=productName%20eq%20%27Microsoft%20Defender%20for%20Containers%27%20and%20armRegionName%20eq%20%27eastus%27
[aws-gd-eks]: https://docs.aws.amazon.com/guardduty/latest/ug/kubernetes-protection.html
[aws-gd-rm]: https://docs.aws.amazon.com/guardduty/latest/ug/runtime-monitoring.html
[aws-gd-rm-eks]: https://docs.aws.amazon.com/guardduty/latest/ug/prereq-runtime-monitoring-eks-support.html
[aws-gd-rm-cov]: https://docs.aws.amazon.com/guardduty/latest/ug/eks-runtime-monitoring-coverage.html
[aws-gd-findings]: https://docs.aws.amazon.com/guardduty/latest/ug/guardduty_findings_cloudwatch.html
[aws-shub]: https://docs.aws.amazon.com/securityhub/latest/userguide/what-is-securityhub.html
[aws-shub-ga]: https://aws.amazon.com/about-aws/whats-new/2025/12/security-hub-near-real-time-risk-analytics
[aws-inspector]: https://docs.aws.amazon.com/inspector/latest/user/what-is-inspector.html
[aws-config]: https://docs.aws.amazon.com/config/latest/developerguide/WhatIsConfig.html
