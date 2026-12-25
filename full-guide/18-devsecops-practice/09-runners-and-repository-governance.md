# Runners and repository governance on Kubernetes

> A self-hosted runner runs whatever workflow reaches it, with whatever its
> Pod can reach. This chapter treats the runner as a trust boundary, scopes it
> per trust level, and governs the repository and the cluster that accept its
> work.

**Estimated time:** ~40 min read · ~10 min hands-on (the lab ran 168 s)

**Tier:** A, kind on a GitHub Actions runner, with no GitHub credential. In
Part 2 of the lab, the GitHub API is a local stand-in. Run the lab only
against clusters and repositories you own.

**Prerequisites:**

- [05.02](../05-security/02-pod-security.md): the `restricted` level, and the
  runtime-socket Pod. This chapter links there rather than repeating it.
- [05.01](../05-security/01-authn-authz-rbac.md): least-privilege RBAC, and
  checking it with `kubectl auth can-i`.
- [07.03](../07-delivery/03-cicd-pipeline.md): the pipeline, and the live
  ruleset query that Part 2 points back to.
- [07.04](../07-delivery/04-gitops-argocd.md): the AppProject, the root-app
  trust anchor, and the manual production sync.
- [18.02](02-devsecops-lifecycle-and-operating-model.md): guardrail versus
  gate.
- [18.08](08-the-pipeline-as-a-target.md), the pipeline as a target. The `GITHUB_TOKEN` settings audit is shared
  with it.

**You'll know after this:**

- explain why an ephemeral runner Pod is the unit of trust
- say why Docker-in-Docker and `docker.sock` break that trust, and show
  `restricted` refusing both
- scope a runner ServiceAccount and a NetworkPolicy for each trust level
- set org Actions policy and repository rulesets as code, and gate the plan
- state what a signed commit proves, and what it does not
- configure Argo CD source integrity in `head` and `strict` mode
- list what could not be run without a credential

<!-- tags: devsecops, ci-cd, github-actions, actions-runner-controller, self-hosted-runners, networkpolicy, rulesets, org-policy, signed-commits, gitsign, argo-cd, gitops, terraform -->

## Why this exists

A self-hosted runner executes whoever's workflow runs, with whatever the Pod
can reach. A workflow file is code, and a change to it can arrive from a
branch, from a fork, or from a pull request by someone outside the team. A
GitHub-hosted runner is a machine that GitHub provides for the job. A
self-hosted runner is a Pod on your cluster network, with a ServiceAccount, a
node under it, and perhaps a route to the API server. The job runs on your
infrastructure, so your infrastructure has to limit what the job can do.

GitHub's secure-use guidance says that self-hosted runners "should almost
never be used for public repositories", and that "there is no way to guarantee
that a self-hosted runner only runs one job". Both quotes come from the
[secure use
reference](https://docs.github.com/en/actions/reference/security/secure-use).
This chapter does not ask whether to run them. It asks how to contain a job
that runs on your own cluster, and how to stop the repository and the cluster
from trusting that job more than they should.

## Mental model

There are three layers. Each answers a different question, and a control at
one layer does not cover the others.

1. **Where the job runs.** The runner Pod, its namespace, its ServiceAccount,
   its node and its network reach. A job from a fork can touch this layer
   directly.
2. **Who may change what runs.** Org Actions policy, the default token
   permissions for workflows, runner groups, and repository rulesets. Rulesets
   decide who can push to `main` or to a tag, and what must be reviewed or
   signed first.
3. **What the cluster accepts.** Argo CD checks the commit it is about to
   sync. The AppProject decides which repository, and which signing keys, count
   as trusted.

Most of this chapter is about the first layer, because that is where a job
turns into a process in your cluster. The second and third layers decide
whether a change reaches that process at all.

### The runner Pod is the unit of trust

The Actions Runner Controller (ARC) is GitHub's controller for self-hosted
runners on Kubernetes. The lab uses its scale-set mode, with the controller
chart and the scale-set chart both at version 0.15.1. Both are published as
OCI charts under this path:

```text
oci://ghcr.io/actions/actions-runner-controller-charts/
```

The controller chart is `gha-runner-scale-set-controller`. The scale-set chart
is `gha-runner-scale-set`. The controller image is built on distroless and
runs as UID 65532, and the chart's default `securityContext` values are empty,
so the lab sets them itself.

In scale-set mode, ARC makes one ephemeral Pod per job. Each runner Pod carries
the label `actions-ephemeral-runner: "True"`, has `RestartPolicy: Never`, and
reads its just-in-time (JIT) configuration from a Secret through an environment
variable. GitHub's guidance says that JIT runners "perform at most one job
before being automatically removed". That single-job lifetime is what makes
the Pod the unit of trust. Nothing from one job stays on the runner for the
next one, so the boundary you need to reason about is the Pod, its
ServiceAccount and its network policy.

The scale set's `containerMode.type` decides how a job reaches a container.
The [deployment guide][arc-deploy] lists the values `dind`, `kubernetes` and
`kubernetes-novolume`. The lab renders the first two, and a third scale set
with no container mode.

- `dind` runs Docker-in-Docker. The chart adds a `dind` container that runs as
  a native sidecar, uses the `docker:dind` image with `privileged: true`, and
  points `DOCKER_HOST` at it.
- `kubernetes` lets the runner create the job's Pods through container hooks.
  The chart creates a ServiceAccount, a Role and a RoleBinding for that, in the
  runner namespace.
- With no container mode, the chart creates a ServiceAccount named
  `<name>-gha-rs-no-permission` and no Role of its own.

The rest of the chapter depends on the difference between the last two.
`kubernetes-novolume` is not rendered in the lab.

## Threats and controls

Each row is a way a self-hosted runner can hand a job more than it should.

| Threat | Control | Goes deeper |
|---|---|---|
| A privileged sidecar or `docker.sock` gives node access | `restricted` refuses both | [05.02](../05-security/02-pod-security.md) |
| A runner on the cluster network reaches the API server and other tenants | Default-deny NetworkPolicy, with DNS and internet egress only | [02.06](../02-networking/06-network-policies.md) |
| A fork or untrusted workflow gets a trusted token | Runner group, a namespace per trust level, a no-permission ServiceAccount, automount off | Trust levels, below |
| Org policy drifts from the reviewed settings | Org policy and rulesets as code, with the plan gated | Org policy and rulesets, below |
| A runner holds a long-lived cloud key | Workload identity, a short-lived federated token (cited, not run) | [14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) |
| An unreviewed push reaches `main` or a tag | Repository rulesets for branches and tags | Org policy and rulesets, below |
| An unsigned or wrong-signer commit reaches the cluster | Argo CD `sourceIntegrity` in `head` or `strict` mode | Argo CD source integrity, below |

Pod-level refusal belongs to [05.02](../05-security/02-pod-security.md), and
the pipeline's gates belong to [07.03](../07-delivery/03-cicd-pipeline.md).
This chapter owns what is specific to a runner and to the repository and
cluster that trust it.

Tag protection rules were sunset on GitHub.com on 2024-08-30. GitHub replaced
them with tag rulesets, so a runbook that still says "enable tag protection"
describes a setting that no longer exists. The
[sunset notice][tag-cl] has the dates. Use the tag ruleset described below
instead.

## The controls, layer by layer

Each subsection says what the control is and what it does not do. The lab
steps that prove it come later, and the sections on what was not run say where
the evidence stops.

### Trust levels

Two trust levels are the smallest useful split, and the lab builds both.

The trusted level serves the repository's own branches. Its runner namespace
holds a scale set in `kubernetes` mode, so the runner has one Role, and that
Role lets it create and read Pods, jobs and secrets in that namespace only.

The fork level serves work from forks and from untrusted sources. Its
namespace holds a scale set with no container mode. Its ServiceAccount is the
no-permission one, with no Role, and its Pod template turns token automount
off.

The lab installs no scale set, because registering one needs a GitHub
credential. It renders the chart for each level, applies the ServiceAccount,
Role and RoleBinding the chart renders, and judges the rendered Pod templates
against a `restricted` namespace. Both namespaces are labelled `restricted`
and sit under the same default-deny NetworkPolicy. A fork does not reach a
trusted token because the fork's namespace has no Role to give it.

The runner group controls which repositories may use a scale set at all. The
namespace controls what the Pod can reach in the cluster. The ServiceAccount
controls what the Pod can ask the API server to do. Automount off keeps the
token out of the Pod. The trusted template does not turn it off, because a
runner in `kubernetes` mode calls the API through its own dedicated
ServiceAccount, which is the exception the baseline allows. Each layer is
needed, because a fork that slips past one still meets the next.

The controller needs its own credential to register runners with GitHub. GitHub
documents three options. A GitHub App needs Administration read and write, and
Metadata read-only, for repository runners. For organization runners it needs
Self-hosted runners read and write. A classic PAT needs `repo` for repository
runners and `admin:org` for organization runners. A fine-grained PAT needs
Administration read and write for repositories, and Administration read and
Self-hosted runners read and write for organizations. Prefer the GitHub App,
and keep its scope to the runners it manages.

### Network reach

A runner Pod should reach DNS, GitHub and the package sources it needs, and
nothing inside the cluster. The lab applies a default-deny NetworkPolicy for
runner Pods, then adds DNS, then adds 443 to `0.0.0.0/0` with the private
ranges `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` and `169.254.0.0/16`
excluded. Network policy details are in
[02.06](../02-networking/06-network-policies.md).

The first sentence above is the goal, and the policy only approximates it. A
NetworkPolicy cannot allow by hostname, so 443 to any public host stays open.
That is broader than "GitHub and the package sources". Narrowing it to named
hosts needs something outside the core NetworkPolicy API, such as an egress
proxy. The lab did not test one.

The lab tests this with a stand-in runner, which is the runner image under the
baseline with its command replaced. It is not a registered runner, and no job
ran. Steps 11 to 13 show what it reached before and after the policy.

Two cautions. First, Kubernetes states that "to use network policies, you must
be using a networking solution which supports NetworkPolicy", and that
"creating a NetworkPolicy resource without a controller that implements it will
have no effect". Check your own CNI before you trust the policy. Second, the
same docs say that traffic to and from the node a Pod runs on is always
allowed, whatever the policy says. The lab ran on one node, so its result for
the API server is an observation about that cluster. Test the same requests on
your own cluster before you rely on it.

Policies in Kubernetes are additive, so each policy only adds the egress a
runner needs on top of the default deny.

### Org policy and rulesets

Org policy and rulesets are GitHub settings. Treat them as code, in Terraform,
so that a change is reviewed and a drift is visible. The lab uses the
`integrations/github` provider, version 6.13.0, and Terraform 1.14.8, the
version the guide's Terraform chapters pin.

The org policy has three settings that matter most here.
`sha_pinning_required` must be `true`, so that actions are pinned to a
full-length commit SHA. The UI guide says reusable workflows can still be
referenced by tag, and step 17 notes where the provider docs word it
differently. `default_workflow_permissions` must be `read`, the restricted
setting. `can_approve_pull_request_reviews` must be `false`, so a workflow
cannot approve its own pull request. The provider's resources are
`github_actions_organization_permissions` and
`github_actions_organization_workflow_permissions`.

Rulesets are the control for branches and tags. The lab's branch ruleset has
`deletion`, `required_signatures`, `pull_request`, `required_status_checks` and
`non_fast_forward`. The lab's tag ruleset has `creation`, `update`, `deletion`,
`required_signatures` and `non_fast_forward`. The `pull_request` rule applies
to a target branch, not to a tag, so a tag ruleset does not carry it. Bypass
actors are the exception list. A `RepositoryRole` bypass actor uses a role ID,
where maintain is 2, write is 4 and admin is 5. Keep the list short, and give
the bypass only to the roles that need it.

The control order is the one the lab uses. `terraform validate` checks the
code against the provider's schema, before any request. A policy gate then
reads the plan, so that a valid plan that weakens a setting still fails. Only
then does an apply run.

A fourth setting, fork pull request approval, has a REST endpoint of its own.
The organization REST API has an endpoint for it,
`PUT /orgs/{org}/actions/permissions/fork-pr-contributor-approval`, with an
`approval_policy` of `first_time_contributors_new_to_github`,
`first_time_contributors` or `all_external_contributors`
([REST reference][rest-perm]). The lab's Terraform does not set it, so that
setting is cited, not run. The sections that follow say where.

Two limits apply to the part that did run. The lab's provider requests went to
a local stand-in for the GitHub API, so the run proves what the provider sends,
not what GitHub accepts. The provider also resolves the owner through the
organization endpoint when it configures, so running it without GitHub needs a
`base_url` that points at a stand-in.

### What a signed commit proves

GitHub verifies GPG, SSH and S/MIME signatures, and shows each commit as
"Verified" or "Unverified". Commits made through the web interface are signed
with GitHub's own key, which is published at
`https://github.com/web-flow.gpg`. The
[signature verification guide][verify-doc] has the details.

A signature proves that the holder of a key signed this exact commit. It does
not prove that the change was reviewed, that the author should be trusted for
this repository, or that the code is safe. The ruleset decides which signatures
are required on `main` and on tags. The AppProject decides which keys Argo CD
trusts. Neither decides whether the change is good.

Gitsign signs with a short-lived certificate from Sigstore instead of a
long-lived key. Its README says that "GitHub doesn't recognize Gitsign
signatures as verified at the moment", because the Sigstore CA root is not in
GitHub's trust root, and the certificates expire, so verifying one needs the
transparency log. A `required_signatures` rule therefore does not accept
gitsign commits as things stand. The lab did not run gitsign, and the lines
below are the README's, not output from the lab. The latest release is
v0.18.0, published 2026-10-20. The README configures it for one repository
with three settings, and prefers `gitsign verify` to `git verify-commit`. The
identity and issuer to pass to `verify` are your own:

```bash
git config --local gpg.x509.program gitsign   # use gitsign for signing
git config --local gpg.format x509            # gitsign expects x509 arguments
git config --local commit.gpgsign true        # sign every commit
gitsign verify --certificate-identity=<your identity> \
  --certificate-oidc-issuer=<your issuer> HEAD
```

The [README][gitsign] has the rest, including its default issuer.

The `Argocd-gpg-seal` trailer is a separate idea. A signed commit that carries
it says that the earlier history was reviewed. Argo CD's strict mode then stops
checking behind that commit. Only a reviewer should write that trailer.

### Argo CD source integrity

Argo CD verifies a commit before it syncs. The configuration lives in the
AppProject, under `.spec.sourceIntegrity`, with one GnuPG policy per repository.
Each policy has a repository URL, which may be a glob, and a `gpg.mode` of
`none`, `head` or `strict`. The `gpg.keys` list holds the key IDs that count as
trusted. The keys themselves live in the ConfigMap `argocd-gpg-keys-cm`, keyed
by key ID. The Argo CD chart 10.11.6 exposes them as `configs.gpg.keys`.

In `head` mode, Argo CD verifies the commit or annotated tag that the target
revision points to. In `strict` mode, it verifies the revision and every
ancestor. That makes `strict` the stricter check, and the cost is that one old
unsigned commit blocks every newer signed head until a seal commit covers it.

When a source fails, the application does not sync. The Argo CD documentation
says that the failing source "will prevent an application from syncing with a
`ResourceComparison` error". The lab shows the message as a `ComparisonError`
from `GIT/GPG`. When enforcement is on, `argocd app sync --local` stops
working.

The lab found a trap. With `syncPolicy.automated` set, the Application's sync
stayed pinned to the unsigned commit that had been refused, and it kept
retrying. A later signed commit did not sync. The final lab starts each sync
by hand, which is the shape 07.04 uses for production.

The lab used Argo CD v3.5.6. On 2026-12-11 the latest Argo CD release was
v3.6.6. Source integrity verification is the replacement for the legacy GPG
verification, which the Argo CD documentation calls "deprecated and will be
removed in the next major Argo CD version". Since Argo CD 3.5, source integrity
cannot be combined with `signatureKeys`.

The [Cited, not run](#cited-not-run) section lists what the lab did not
run, each with its source. It covers the real ARC registration, GitHub's
side of the org policy and the rulesets, gitsign, cloud workload identity,
a Kubernetes-mode runner under the NetworkPolicy and other CNIs.

## Diagrams

The first diagram shows the two trust levels. Both namespaces sit under the
same default-deny egress. Only the trusted one has a Role, and only the trusted
one can reach what the Role allows.

### Diagram: trust levels

```mermaid
flowchart TB
  subgraph trusted["trusted namespace, restricted"]
    rt["runner Pod"] --> srt["ServiceAccount with a Role"]
    srt --> rolet["pods, jobs and secrets in this namespace"]
  end
  subgraph fork["fork namespace, restricted"]
    rf["runner Pod"] --> srf["no-permission ServiceAccount"]
    srf --> nor["no Role and no token"]
  end
  egress["default-deny egress: DNS, 443 to the internet, private ranges blocked"]
  trusted --- egress
  fork --- egress
  %% icon: rolet boxes
```

The second diagram shows the path from a commit to the cluster. A change must
clear the branch ruleset, or the tag ruleset for a release tag, before it
reaches the ref that Argo CD tracks. Argo CD then verifies the commit against
the AppProject before it syncs.

### Diagram: commit to cluster

```mermaid
flowchart LR
  c["signed commit on a branch"] --> pr["pull request, reviewed"]
  pr --> rs["branch ruleset on main: pull_request, required_signatures, non_fast_forward"]
  rs --> ref["ref Argo CD tracks"]
  tg["tag ruleset: creation, update, deletion, required_signatures"] --> ref
  ref --> argo["Argo CD: AppProject sourceIntegrity, head or strict"]
  argo --> ok["sync by operation, when the commit verifies"]
  argo --> no["ComparisonError, sync refused"]
```

## Hands-on

The lab is one script, `examples/security-lab/labs/18-09.sh`, and its
recording is `examples/security-lab/evidence/18-09.txt`. It runs three parts on
one kind cluster and one machine, with no GitHub credential:

1. Part 1, steps 1 to 14: the ARC controller under `restricted`, the runner
   Pod templates the chart renders, the Roles it creates, and a stand-in
   runner behind a NetworkPolicy.
2. Part 2, steps 15 to 19: an org Actions policy and two rulesets as
   Terraform, against a local stand-in for the GitHub API.
3. Part 3, steps 20 to 30: signed commits, and Argo CD refusing to sync a
   commit that its project does not trust. Step 31 cleans up.

Nothing registers with GitHub and no job runs. Every command and output block
below comes from the recorded run. A few commands call helper functions that
the script defines. Each helper is shown where it is first used, so the steps
can be run by hand.

The script refuses to start unless the kubectl context starts with `kind-`.
It also refuses if the cluster already holds Argo CD or ARC custom resource
definitions, or a `p18-09` namespace, because it removes both at the end. Run
it only on a kind cluster you own.

### Lab header

- Run: [run 6 on GitHub Actions][run6], the run whose recording backs every
  output block here. The runner is an Ubuntu 26.04.1 machine with 4 vCPU
  and about 15 GiB of memory.
- Tier A: one kind node, Kubernetes v1.37.0, kind v0.33.0, kubectl v1.37.2,
  Helm v3.22.1. The run took 168 s, and all 25 checks passed.
- Terraform 1.14.8, with the zip checked against the release SHA-256 sums and
  against the sum pinned in the script before it is unpacked.
- GitHub provider 6.13.0, used in the policy part of this chapter.
- ARC chart 0.15.1, pulled by digest. The controller chart digest is
  `sha256:c2497a6dedaaa723322abfe9ea2f5a81b9b8fbb90b38e45d7835b6c7629a3aae`.
  The scale-set chart digest is
  `sha256:2ae7e43db61047aa3c4182e73c8f58ace35e796fa07d41b64fb3c39e81e1f365`.
- Runner image: `ghcr.io/actions/actions-runner:2.338.1`, pinned by digest
  `sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690`.
- Argo CD: chart 10.11.6 and image `quay.io/argoproj/argocd:v3.5.6`. The image
  digest is
  `sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335`
  and the chart digest is
  `sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6`.

#### What did not work the first time

The recording is the sixth run. The first four changed the lab, the fifth was
the earlier recording, and the sixth reran the lab after step 0 changed so
that Terraform is unpacked and run only once both checks have passed:

- **Run 1.** Argo CD could not list refs from a repository served as plain
  files by a small HTTP server. The error was `failed to list refs:
  unexpected EOF`, because Argo CD's Git library does not speak that protocol.
  The lab now serves the repository with `git http-backend` behind a short
  Python server, and reaches it through a Service and an EndpointSlice. In the
  same run, the first request from the stand-in to the victim Service got
  `connection refused`, because the Service had no endpoint yet. The lab now
  waits for the endpoint.
- **Runs 2 and 3.** With `syncPolicy.automated`, a later signed commit did not
  sync, in both runs. Run 3 printed the Application's operation, which stayed
  `Running` on the refused commit with `Retrying attempt #4` in its message.
  Run 2 showed only that the later commit did not sync. The lab now starts
  each sync by
  setting the Application `operation`, which is the shape of the manual
  production sync in 07.04. Argo CD's message also carried the committer's email
  address, so the lab's Git email is the non-address `lab`.
- **Run 4.** It passed, but five waits (steps 26 to 30) ran to their 90 s
  limit, because
  `status.reconciledAt` did not move on a refresh. The wait now watches
  `status.sync.revision`. Run 4 took 633 s and run 5 took 168 s.
- **Run 5.** It passed in 168 s and was the recording until step 0 changed.
- **Run 6.** The recording. It passed in 168 s as well.

The transcript turns `/home/runner` into `<home>`, so the output of `touch`
in step 10 shows `<home>/probe`.

### Before you start

The commands assume a linux/amd64 host, because step 0 downloads the
`linux_amd64` Terraform build. Docker must run on the same host as kind, since
step 22 points the cluster at that host's Docker network. GNU `sed` is needed
for `sed -i`, which the BSD `sed` on macOS reads differently. Make the working
directory and put the tools you unpack on `PATH`:

```bash
mkdir -p bin charts tf
export PATH="$PWD/bin:$PATH"
```

`charts/` has to exist before `helm pull -d charts` runs. Part 2 and Part 3
also use two small Python servers that exist only as heredocs inside the lab
script. Extract them once from a checkout of this guide, where `LAB` is the
path of `18-09.sh`, and the commands in the later steps find them in the
working directory:

```bash
LAB=/path/to/checkout/full-guide/examples/security-lab/labs/18-09.sh
sed -n '/^cat > mock_github.py <<.PY.$/,/^PY$/p' "$LAB" | sed '1d;$d' > mock_github.py
sed -n '/^cat > git_http.py <<.PY.$/,/^PY$/p' "$LAB" | sed '1d;$d' > git_http.py
wc -l mock_github.py git_http.py
```

The two files are 72 and 55 lines.

### Step 0: the tools

Step 0 checks the tools before anything runs. The Terraform zip is compared
with the SHA-256 sums that HashiCorp publishes for the release, and with the
sum pinned in the script. A mismatch in either stops the step before the zip
is unpacked, so Terraform never runs from a file that failed a check.

```bash
curl -fsSLO https://releases.hashicorp.com/terraform/1.14.8/terraform_1.14.8_linux_amd64.zip
curl -fsSLO https://releases.hashicorp.com/terraform/1.14.8/terraform_1.14.8_SHA256SUMS
```

```bash
grep ' terraform_1.14.8_linux_amd64.zip$' terraform_1.14.8_SHA256SUMS | sha256sum -c -
```

<!-- gate: output -->
```text
terraform_1.14.8_linux_amd64.zip: OK
```

```bash
unzip -q -o terraform_1.14.8_linux_amd64.zip -d bin
terraform version | head -1
```

<!-- gate: output -->
```text
Terraform v1.14.8

check: PASS terraform matches the checksum pinned in this script
```

```bash
kubectl version --client | head -1
```

<!-- gate: output -->
```text
Client Version: v1.37.2
```

```bash
helm version --short
```

<!-- gate: output -->
```text
v3.22.1+gd6c1a0e
```

```bash
jq --version
```

<!-- gate: output -->
```text
jq-1.8.1
```

```bash
git --version
```

<!-- gate: output -->
```text
git version 2.56.1
```

```bash
gpg --version | head -1
```

<!-- gate: output -->
```text
gpg (GnuPG) 2.4.8
```

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,VERSION:.status.nodeInfo.kubeletVersion
```

<!-- gate: output -->
```text
NAME                      VERSION
bookstore-control-plane   v1.37.0
```

### Part 1: ARC on kind, no GitHub credential (steps 1 to 9)

The commands use shell variables for the pinned versions and digests, each
taken from the publisher (the facts are in the Lab header). The images are
pinned by digest, with the tag in a comment, as the baseline requires.

```bash
ARC_VER=0.15.1
ARC_CTL_CHART_DIGEST=sha256:c2497a6dedaaa723322abfe9ea2f5a81b9b8fbb90b38e45d7835b6c7629a3aae
ARC_RS_CHART_DIGEST=sha256:2ae7e43db61047aa3c4182e73c8f58ace35e796fa07d41b64fb3c39e81e1f365
ARC_CTL_IMAGE_TAG='0.15.1@sha256:4b51a20db717b194e2f3fa96cfe2ddcb21602811f79053c75fd1a383517b9f90'
RUNNER_IMAGE='ghcr.io/actions/actions-runner:2.338.1@sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690'
BUSYBOX_IMAGE='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662'  # busybox:1.36
T=p18-09-runners-trusted   # the trusted runner namespace
F=p18-09-runners-fork      # the fork runner namespace
```

`chart_pull` pulls a chart by version and fails if the digest Helm reports is
not the pinned one. When the digest differs it also deletes the pulled
tarball, so the `helm install` that follows has nothing to install. The
script's copy also writes a marker file that its own checks read.

```bash
chart_pull() {
  local out
  out=$(helm pull "$1" --version "$2" -d charts 2>&1) || { echo "$out"; return 1; }
  echo "$out"
  echo "$out" | grep -q "Digest: $3" || {
    echo "digest differs from the pinned $3"
    rm -f "charts/$(basename "$1")-$2.tgz"
    return 1
  }
}
```

#### Step 1: seven namespaces, each labelled restricted before anything runs

Each namespace gets its Pod Security label before any Pod is created in it.
The label sets the `restricted` level from the [Pod Security
Standards][pss].
Save this as `namespaces.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-controller
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-runners-trusted
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-runners-fork
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-victim
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-09-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```bash
kubectl apply -f namespaces.yaml
```

<!-- gate: output -->
```text
namespace/p18-09-controller created
namespace/p18-09-runners-trusted created
namespace/p18-09-runners-fork created
namespace/p18-09-victim created
namespace/p18-09-git created
namespace/p18-09-argocd created
namespace/p18-09-app created
```

The label query returns every namespace of the lab. Seven of them carry the
`restricted` enforce label, so the list is the full set.

```bash
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o name | grep p18-09 | sort
```

<!-- gate: output -->
```text
namespace/p18-09-app
namespace/p18-09-argocd
namespace/p18-09-controller
namespace/p18-09-git
namespace/p18-09-runners-fork
namespace/p18-09-runners-trusted
namespace/p18-09-victim
```

#### Step 2: charts pulled by version and compared with the pinned digest

The two ARC charts are pulled at version 0.15.1. The helper prints the digest
the registry returned, and the check line confirms that both match the digest
pinned in the lab. The chart sources are the two OCI paths in the [deployment
guide][arc-deploy].

```bash
chart_pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller "$ARC_VER" "$ARC_CTL_CHART_DIGEST"
```

<!-- gate: output -->
```text
Pulled: ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller:0.15.1
Digest: sha256:c2497a6dedaaa723322abfe9ea2f5a81b9b8fbb90b38e45d7835b6c7629a3aae
```

```bash
chart_pull oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set "$ARC_VER" "$ARC_RS_CHART_DIGEST"
```

<!-- gate: output -->
```text
Pulled: ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set:0.15.1
Digest: sha256:2ae7e43db61047aa3c4182e73c8f58ace35e796fa07d41b64fb3c39e81e1f365

check: PASS both ARC charts match their pinned digests
```

#### Step 3: the chart sets no security context, so the values do

The controller chart sets no security context of its own. Its values default
`podSecurityContext`, `securityContext` and `resources` to empty maps, as the
output below shows. The values file carries the
[baseline](../01-core-workloads/01-pods.md#baseline) instead, and pins the
controller image by digest. Save it as `ctl-values.yaml`. The shell expands
`$ARC_CTL_IMAGE_TAG`, so write it with a heredoc:

```bash
cat > ctl-values.yaml <<EOF
image:
  tag: "$ARC_CTL_IMAGE_TAG"      # 0.15.1 by digest
flags:
  logLevel: "info"
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 65532
  runAsGroup: 65532
  seccompProfile:
    type: RuntimeDefault
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
resources:
  requests: {cpu: 50m, memory: 64Mi}
  limits: {memory: 256Mi}          # requests and a memory limit, per 01.03
EOF
```

The UID 65532 is the one the controller image declares. Its
[Dockerfile][arc-dockerfile] ends with `USER 65532:65532`. The `resources`
block follows [01.03](../01-core-workloads/03-resources-and-qos.md): requests,
and a memory limit. The controller needs its ServiceAccount token to call the
API, so this file does not turn automount off for it.

```bash
helm show values charts/gha-runner-scale-set-controller-0.15.1.tgz | grep -E '^(podSecurityContext|securityContext|resources):'
```

<!-- gate: output -->
```text
podSecurityContext: {}
securityContext: {}
resources: {}
```

```bash
helm install arc charts/gha-runner-scale-set-controller-0.15.1.tgz -n p18-09-controller -f ctl-values.yaml --wait --timeout 5m | head -3
```

<!-- gate: output -->
```text
NAME: arc
LAST DEPLOYED: Mon Dec 21 22:04:38 2026
NAMESPACE: p18-09-controller
```

```bash
kubectl -n p18-09-controller get pods
```

<!-- gate: output -->
```text
NAME                                     READY   STATUS    RESTARTS   AGE
arc-gha-rs-controller-74c6b956b9-xjghq   1/1     Running   0          2s

check: PASS the controller is Running under restricted
```

#### Step 4: what the controller runs as, and the scale-set CRDs it brought

The controller runs as UID and GID 65532 with no escalation, a read-only root
and every capability dropped. The image is the controller image pinned by
digest.

```bash
kubectl -n p18-09-controller get pod -o jsonpath='{.items[0].spec.containers[0].image}{"\n"}'
```

<!-- gate: output -->
```text
ghcr.io/actions/gha-runner-scale-set-controller:0.15.1@sha256:4b51a20db717b194e2f3fa96cfe2ddcb21602811f79053c75fd1a383517b9f90
```

```bash
kubectl -n p18-09-controller get pod -o jsonpath='{.items[0].spec.securityContext}{"\n"}{.items[0].spec.containers[0].securityContext}{"\n"}'
```

<!-- gate: output -->
```text
{"runAsGroup":65532,"runAsNonRoot":true,"runAsUser":65532,"seccompProfile":{"type":"RuntimeDefault"}}
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}
```

The chart installs four CRDs for the scale set. Each one is an
`actions.github.com` resource.

```bash
kubectl get crd -o name | grep actions.github.com
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io/autoscalinglisteners.actions.github.com
customresourcedefinition.apiextensions.k8s.io/autoscalingrunnersets.actions.github.com
customresourcedefinition.apiextensions.k8s.io/ephemeralrunners.actions.github.com
customresourcedefinition.apiextensions.k8s.io/ephemeralrunnersets.actions.github.com
```

The controller's ClusterRole grants more than its own resources. Apart from
the `actions.github.com` rules, it lists and watches Pods, ServiceAccounts,
RoleBindings and Roles, and it can patch Roles. A controller that can patch
Roles can change what a runner may do, so the Roles it writes are the part of
the scale set to review.

```bash
kubectl get clusterrole arc-gha-rs-controller -o json | jq -r '.rules[] | select(.apiGroups[0] != "actions.github.com") | "\(.apiGroups | join(",") | if . == "" then "core" else . end): \(.resources | join(",")): \(.verbs | join(","))"'
```

<!-- gate: output -->
```text
core: pods: list,watch
core: serviceaccounts: list,watch
rbac.authorization.k8s.io: rolebindings: list,watch
rbac.authorization.k8s.io: roles: list,watch,patch
```

#### Step 5: render a scale set three ways, and the Roles the chart creates

The lab renders three scale sets with the chart: one in Kubernetes container
mode for trusted work, one for fork runners with no container mode and so no
permissions, and one in Docker-in-Docker mode. The container mode is set with
`containerMode.type` (values `dind`, `kubernetes` and `kubernetes-novolume`,
per the [deployment guide][arc-deploy]). The same guide says to "create your
runner pods in a different namespace than the namespace containing your
operator pods". It also warns that Kubernetes mode without a job container
"can give the runner pod elevated privileges with the Kubernetes API server".
The Role below is what that warning refers to.

The `example-org` URL and the `arc-github-app` Secret name in the values are
placeholders. Nothing is installed, so the chart never reads the Secret. Each
file gives the runner container the baseline. The three files differ in the
fields that carry the teaching, so they are shown in full. The first renders
Docker-in-Docker:

```bash
cat > dind-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: dind
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
containerMode:
  type: dind
template:
  spec:
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
```

UID 1001 is the user the runner image declares. The trusted set uses
`kubernetes` mode, with a work volume claim for the job's files and `fsGroup`
so that volume is writable by the runner's group:

```bash
cat > trusted-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: trusted
runnerGroup: trusted
minRunners: 0
maxRunners: 3
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
containerMode:
  type: kubernetes
  kubernetesModeWorkVolumeClaim:
    accessModes: ["ReadWriteOnce"]
    storageClassName: standard
    resources:
      requests:
        storage: 1Gi
template:
  spec:
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      fsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
```

The fork set has no container mode, its own runner group, and turns the token
off in its Pod template:

```bash
cat > fork-values.yaml <<EOF
githubConfigUrl: https://github.com/example-org/example-repo
githubConfigSecret: arc-github-app
runnerScaleSetName: untrusted
runnerGroup: untrusted
minRunners: 0
maxRunners: 2
controllerServiceAccount:
  namespace: p18-09-controller
  name: arc-gha-rs-controller
template:
  spec:
    automountServiceAccountToken: false
    securityContext:
      runAsNonRoot: true
      runAsUser: 1001
      runAsGroup: 1001
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: runner
        image: $RUNNER_IMAGE
        command: ["/home/runner/run.sh"]
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests: {cpu: 500m, memory: 1Gi}
          limits: {memory: 2Gi}
EOF
```

Two helpers render the chart. `apply_roles` applies only the named templates,
here the ServiceAccount, Role and RoleBinding. The chart gives each Role a
finalizer, `actions.github.com/cleanup-protection`, that only a running scale
set removes, so the helper strips it before it applies. Do not strip it on a
cluster that runs real scale sets. `asrs_pod` renders the
AutoscalingRunnerSet, has the API server fill in defaults with a server-side
dry run, and cuts out its Pod template as a Pod that a namespace can judge:

```bash
RS=charts/gha-runner-scale-set-0.15.1.tgz
apply_roles() {   # apply_roles RELEASE NAMESPACE VALUES TEMPLATE...
  local rel=$1 ns=$2 vals=$3 args=() t
  shift 3
  for t in "$@"; do args+=(--show-only "templates/$t.yaml"); done
  helm template "$rel" "$RS" -n "$ns" -f "$vals" "${args[@]}" \
    | sed '/^  finalizers:$/,/cleanup-protection/d' | kubectl apply -f -
}
asrs_pod() {      # asrs_pod RELEASE NAMESPACE VALUES POD-NAME
  helm template "$1" "$RS" -n "$2" -f "$3" --show-only templates/autoscalingrunnerset.yaml > "$1-asrs.yaml"
  kubectl create --dry-run=server -f "$1-asrs.yaml" -o json | jq --arg n "$4" --arg ns "$2" \
    '{apiVersion:"v1",kind:"Pod",metadata:{name:$n,namespace:$ns,labels:{"actions-ephemeral-runner":"True"}},spec:.spec.template.spec}'
}
```

```bash
apply_roles trusted $T trusted-values.yaml kube_mode_serviceaccount kube_mode_role kube_mode_role_binding
```

<!-- gate: output -->
```text
serviceaccount/trusted-gha-rs-kube-mode created
role.rbac.authorization.k8s.io/trusted-gha-rs-kube-mode created
rolebinding.rbac.authorization.k8s.io/trusted-gha-rs-kube-mode created
```

```bash
apply_roles untrusted $F fork-values.yaml no_permission_serviceaccount
```

<!-- gate: output -->
```text
serviceaccount/untrusted-gha-rs-no-permission created
```

```bash
apply_roles dind $T dind-values.yaml no_permission_serviceaccount
```

<!-- gate: output -->
```text
serviceaccount/dind-gha-rs-no-permission created
```

The Docker-in-Docker render gives the runner a privileged sidecar. The `jq`
filter below prints its image and privilege.

```bash
asrs_pod dind $T dind-values.yaml tmpl-dind > tmpl-dind.json; jq -r '.spec | (.initContainers[] | select(.name=="dind") | "dind sidecar: image \(.image), privileged \(.securityContext.privileged)"), ("runner container: " + .containers[0].name)' tmpl-dind.json
```

<!-- gate: output -->
```text
dind sidecar: image docker:dind, privileged true
runner container: runner
```

```bash
asrs_pod trusted $T trusted-values.yaml tmpl-trusted > tmpl-trusted.json; jq -r '.spec | "kubernetes mode: serviceAccount \(.serviceAccountName), work volume \(.volumes[0] | keys | join(","))"' tmpl-trusted.json
```

<!-- gate: output -->
```text
kubernetes mode: serviceAccount trusted-gha-rs-kube-mode, work volume ephemeral,name
```

```bash
asrs_pod untrusted $F fork-values.yaml tmpl-fork > tmpl-fork.json; jq -r '.spec | "fork set: serviceAccount \(.serviceAccountName), automountServiceAccountToken \(.automountServiceAccountToken)"' tmpl-fork.json
```

<!-- gate: output -->
```text
fork set: serviceAccount untrusted-gha-rs-no-permission, automountServiceAccountToken false
```

The chart's Kubernetes-mode Role grants Pod, exec, log, Job and Secret access
in the runner namespace. Read it on the cluster:

```bash
kubectl -n $T get role trusted-gha-rs-kube-mode -o json | jq -r '.rules[] | "\(.resources | join(",")): \(.verbs | join(","))"'
```

<!-- gate: output -->
```text
pods: get,list,create,delete
pods/exec: get,create
pods/log: get,list,watch
jobs: get,list,create,delete
secrets: get,list,create,delete
```

#### Step 6: deliberate, the Docker-in-Docker template is refused

This step is deliberate. The Docker-in-Docker template is a privileged
`docker:dind` native sidecar with an unpinned tag. The server dry run shows
restricted refusing it.

The [Docker security notes][docker-security] say "only trusted users should
be allowed to control your Docker daemon". The `dind` sidecar runs that daemon
with privilege, and the chart points the runner's `DOCKER_HOST` at it, so any
job on the runner controls the daemon. The
[Docker post-install notes][docker-postinstall] add that "the `docker` group
grants root-level privileges to the user".

```bash
kubectl apply --dry-run=server -f tmpl-dind.json
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "tmpl-dind.json": pods "tmpl-dind" is forbidden: violates PodSecurity "restricted:latest": privileged (container "dind" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (containers "init-dind-externals", "dind" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers "init-dind-externals", "dind" must set securityContext.capabilities.drop=["ALL"])

check: PASS restricted refuses the Docker-in-Docker pod template
```

The refusal names three violations:

- `privileged`, on the `dind` container.
- `allowPrivilegeEscalation`, on both `init-dind-externals` and `dind`.
- Unrestricted capabilities, on both `init-dind-externals` and `dind`.

#### Step 7: deliberate, a Pod that mounts the host Docker socket is refused

This step is also deliberate. Some runner setups mount the host's Docker
socket into the job instead of running a daemon in a sidecar. The manifest
below is the runner image under the full baseline. It differs only in the
`hostPath` volume. It is never created: the step is a server dry run. Save it
as `dockersock.yaml`.

<!-- gate: insecure-on-purpose -->
```yaml
# INSECURE ON PURPOSE: a Pod that mounts the host Docker socket. Lab cluster only.
apiVersion: v1
kind: Pod
metadata:
  name: dockersock
  namespace: p18-09-runners-trusted
  labels:
    actions-ephemeral-runner: "True"
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: runner
      image: ghcr.io/actions/actions-runner@sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690 # 2.338.1
      command: ["/home/runner/run.sh"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 500m, memory: 1Gi}
        limits: {memory: 2Gi}
      volumeMounts:
        - name: docker-sock
          mountPath: /var/run/docker.sock
  volumes:
    - name: docker-sock
      hostPath:
        path: /var/run/docker.sock
        type: Socket
```

```bash
kubectl apply --dry-run=server -f dockersock.yaml
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "dockersock.yaml": pods "dockersock" is forbidden: violates PodSecurity "restricted:latest": restricted volume types (volume "docker-sock" uses restricted volume type "hostPath")

check: PASS restricted refuses the hostPath docker.sock pod
```

The only violation is the volume type. The host socket is a route to the host
daemon, and the restricted level refuses `hostPath` volumes outright. The Pod
Security chapter, [05.02](../05-security/02-pod-security.md), shows the same
route with the containerd socket. Docker's socket is the same idea, with the
Docker daemon behind it.

#### Step 8: the Kubernetes-mode and fork templates are admitted

The two hardened templates from step 5 pass a server dry run in a restricted
namespace. Neither template needs an exception.

```bash
kubectl apply --dry-run=server -f tmpl-trusted.json
```

<!-- gate: output -->
```text
pod/tmpl-trusted created (server dry run)
```

```bash
kubectl apply --dry-run=server -f tmpl-fork.json
```

<!-- gate: output -->
```text
pod/tmpl-fork created (server dry run)

check: PASS restricted admits the hardened Kubernetes-mode and fork templates
```

#### Step 9: what each runner ServiceAccount can do

The `can-i` checks ask the API server, not the chart. The Kubernetes-mode
ServiceAccount can create Pods and read Secrets in its own namespace. It cannot
create Pods in the victim namespace, and it cannot read Secrets in
`kube-system`. The fork ServiceAccount can do neither in its own namespace.

```bash
kubectl auth can-i create pods -n $T --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
yes
```

```bash
kubectl auth can-i get secrets -n $T --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
yes
```

```bash
kubectl auth can-i create pods -n p18-09-victim --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
no
```

```bash
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
no
```

```bash
kubectl auth can-i create pods -n $F --as=system:serviceaccount:$F:untrusted-gha-rs-no-permission
```

<!-- gate: output -->
```text
no
```

```bash
kubectl auth can-i get secrets -n $F --as=system:serviceaccount:$F:untrusted-gha-rs-no-permission
```

<!-- gate: output -->
```text
no
```

The Kubernetes-mode ServiceAccount holds the most power of the three, and its
grant stops at its own namespace. The fork ServiceAccount has no grant at all
for Pods or Secrets. The [deployment
guide][arc-deploy]
puts runner Pods in a namespace apart from the controller's for this reason.

### Part 1b: stand-in runner, NetworkPolicy, trust levels (steps 10 to 14)

The earlier steps set up the controller, the runner namespaces and the
ServiceAccounts. This part asks what a runner can reach once it is running.

A real runner registers with GitHub, and registering needs a GitHub App or a
personal access token. The lab has neither, so it runs a stand-in: a Pod
that uses the runner image, with its command replaced. The stand-in is not
a runner. It never registered with GitHub, and no job ran in these steps.
It shows the environment a runner would start in. For the credentials a real
runner needs, see
[ARC authentication][arc-auth].

The question here is not whether a runner is safe. GitHub's
[secure-use guide][secure-use] says there is no way to guarantee that a
self-hosted runner only runs one job. The question is what a compromised
runner can still do, and how far a runner from a fork can get.

The commands below use `$T` and `$F`, the trusted and fork runner namespaces
from the earlier steps. The manifests `standin.yaml`, `victim.yaml` and
`netpol.yaml` are shown in full where each is first applied.

#### Step 10: the stand-in runner

The stand-in is the runner image under the baseline from
[Part 05 ch.02](../05-security/02-pod-security.md), with its command replaced
by `sleep`. The lab puts one in each runner namespace. Each has its own
ServiceAccount, which has automount off, and the Pod sets it off as well. The
root filesystem is read-only, and the three `emptyDir` volumes cover the paths
the runner writes: `_work`, `_diag` and `/tmp`. Save this as `standin.yaml`.
The first two documents are the trusted namespace and the last two are the
fork namespace:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: standin
  namespace: p18-09-runners-trusted
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: standin
  namespace: p18-09-runners-trusted
  labels:
    actions-ephemeral-runner: "True"
spec:
  serviceAccountName: standin
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    fsGroup: 1001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: runner
      image: ghcr.io/actions/actions-runner@sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690 # 2.338.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - name: work
          mountPath: /home/runner/_work
        - name: diag
          mountPath: /home/runner/_diag
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: work
      emptyDir: {}
    - name: diag
      emptyDir: {}
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: standin
  namespace: p18-09-runners-fork
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: standin
  namespace: p18-09-runners-fork
  labels:
    actions-ephemeral-runner: "True"
spec:
  serviceAccountName: standin
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1001
    runAsGroup: 1001
    fsGroup: 1001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: runner
      image: ghcr.io/actions/actions-runner@sha256:e275409999c37162649aa050ca573f03eab2eabcb3a1e7fcc47548de6b4f9690 # 2.338.1
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 1Gi}
      volumeMounts:
        - name: work
          mountPath: /home/runner/_work
        - name: diag
          mountPath: /home/runner/_diag
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: work
      emptyDir: {}
    - name: diag
      emptyDir: {}
    - name: tmp
      emptyDir: {}
```

Apply it, then wait for it in both namespaces.

```bash
kubectl apply -f standin.yaml
```

<!-- gate: output -->
```text
serviceaccount/standin created
pod/standin created
serviceaccount/standin created
pod/standin created
```

```bash
kubectl -n $T wait --for=condition=Ready pod/standin --timeout=300s
```

<!-- gate: output -->
```text
pod/standin condition met
```

```bash
kubectl -n $F wait --for=condition=Ready pod/standin --timeout=300s
```

<!-- gate: output -->
```text
pod/standin condition met
```

The identity comes first. The UID is 1001, the image's `runner` user. The
groups are the image's own: the image creates a `docker` group with GID 123.
The output also lists `sudo` (27) and `users` (100). Neither is a control,
and a reader should not count them as one.

```bash
kubectl -n $T exec standin -- id
```

<!-- gate: output -->
```text
uid=1001(runner) gid=1001(runner) groups=1001(runner),27(sudo),100(users),123(docker)
```

No ServiceAccount token is mounted. The directory the API client reads from
does not exist.

```bash
kubectl -n $T exec standin -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1 | head -1'
```

<!-- gate: output -->
```text
ls: cannot access '/var/run/secrets/kubernetes.io/serviceaccount': No such file or directory
```

The runner writes its work under `_work`, which is an `emptyDir`, so that
write succeeds.

```bash
kubectl -n $T exec standin -- sh -c 'touch "$HOME/_work/probe" && echo "wrote a file under _work"'
```

<!-- gate: output -->
```text
wrote a file under _work
```

The home directory is on the read-only root, so the same kind of write fails
there. The transcript prints the home path as `<home>` in the error.

```bash
kubectl -n $T exec standin -- sh -c 'touch "$HOME/probe" 2>&1; echo "exit=$?"'
```

<!-- gate: output -->
```text
touch: cannot touch '<home>/probe': Read-only file system
exit=1
```

Last, the runner binary runs from the read-only root and reports its version.

```bash
kubectl -n $T exec standin -- sh -c '"$HOME/bin/Runner.Listener" --version 2>&1 | grep -E "^[0-9]+[.][0-9]+[.][0-9]+$"'
```

<!-- gate: output -->
```text
2.338.1
```

Together these show a non-root process with no API token and a read-only
root. They do not show that the runner is safe. A runner that can write to
`_work` and run what a job hands it still has a working workspace. The
next steps test the network and the trust levels.

#### Step 11: a victim, and what the runner reaches before any policy

The victim is a second workload in its own namespace, `p18-09-victim`. It
stands for anything a runner should not reach: a service in another
namespace, the API server, or the internet. It is a busybox HTTP server under
the full baseline, with a `readinessProbe`, and a Service in front of it. The
lab waits for the victim's Service to publish an endpoint before it sends
any request, because that wait was added after a run 1 failure. Save this as
`victim.yaml`. The shell expands `$BUSYBOX_IMAGE`, which carries the digest,
so write it with a heredoc:

```bash
cat > victim.yaml <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: victim
  namespace: p18-09-victim
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: victim
  namespace: p18-09-victim
  labels:
    app: victim
spec:
  serviceAccountName: victim
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: httpd
      image: $BUSYBOX_IMAGE
      command: ["sh", "-c", "echo victim > /www/index.html && exec httpd -f -p 8080 -h /www"]
      ports:
        - containerPort: 8080
      readinessProbe:
        httpGet:
          port: 8080
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: www
          mountPath: /www
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: www
      emptyDir: {}
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: victim
  namespace: p18-09-victim
spec:
  selector:
    app: victim
  ports:
    - port: 8080
      targetPort: 8080
EOF
```

Apply it and wait for the Pod:

```bash
kubectl apply -f victim.yaml
```

<!-- gate: output -->
```text
serviceaccount/victim created
pod/victim created
service/victim created
```

```bash
kubectl -n p18-09-victim wait --for=condition=Ready pod/victim --timeout=120s
```

<!-- gate: output -->
```text
pod/victim condition met
```

`until_endpoints` is the lab's helper. It waits up to 60 s for the victim
Service to have an endpoint in its EndpointSlice, then waits 3 s more for
kube-proxy:

```bash
until_endpoints() {
  local i
  for i in $(seq 1 30); do
    kubectl -n p18-09-victim get endpointslices -l kubernetes.io/service-name=victim -o jsonpath='{.items[0].endpoints[0].addresses[0]}' 2>/dev/null | grep -q . && break
    sleep 2
  done
  sleep 3
  echo "victim Service has an endpoint"
}
```

```bash
until_endpoints
```

<!-- gate: output -->
```text
victim Service has an endpoint
```

Before any NetworkPolicy exists, the stand-in reaches all three targets. The
victim answers on port 8080. The API server answers on `/version`. The
`-k` flag skips certificate checks, so that request shows reachability, not
identity. `api.github.com` answers on `/zen`. The request carries no
credential, and in this recording GitHub answered it with HTTP 403, where the
earlier recording got 200. Either status is a reply from GitHub, so the path
to it is open.

```bash
kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null -w 'victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/
```

<!-- gate: output -->
```text
victim http=200
```

```bash
kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null -w 'API server http=%{http_code}\n' https://kubernetes.default.svc/version
```

<!-- gate: output -->
```text
API server http=200
```

```bash
kubectl -n $T exec standin -- curl -sS -m 10 -o /dev/null -w 'api.github.com http=%{http_code}\n' https://api.github.com/zen
```

<!-- gate: output -->
```text
api.github.com http=403
```

That is the starting point. A runner in this namespace reaches a service in
another namespace, the API server and the public internet. The policy in the
next step closes the first two.

#### Step 12: the NetworkPolicy for runner Pods

The policy has two objects. `default-deny` denies by default. `runner-egress`
adds back what a runner needs: DNS to `kube-dns`, and TCP 443 to `0.0.0.0/0`
except four private and link-local ranges: `10.0.0.0/8`, `172.16.0.0/12`,
`192.168.0.0/16` and `169.254.0.0/16`. The victim's port 8080 is in no allow
rule.

NetworkPolicies are additive. Each one adds allows, and none of them removes
another's allow or deny.

Three fields need a word. `policyTypes: ["Ingress", "Egress"]` on
`default-deny` selects every Pod in the namespace and lists no allows, so
nothing enters or leaves. The DNS rule names the `kube-dns` Pods by the
`k8s-app: kube-dns` label that kind's CoreDNS carries, so check that label on
your cluster. The `ipBlock` allows the internet, and `except` cuts out the
private and link-local ranges. A cluster's Pod and Service addresses normally
sit in them, which is how the policy keeps a runner off other namespaces and
the API server, so check your cluster's ranges against the list. Save this as
`netpol.yaml`. The first two documents are the trusted namespace and the last
two are the fork namespace:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-09-runners-trusted
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: runner-egress
  namespace: p18-09-runners-trusted
spec:
  podSelector:
    matchLabels:
      actions-ephemeral-runner: "True"
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
      ports:
        - protocol: TCP
          port: 443
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-09-runners-fork
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: runner-egress
  namespace: p18-09-runners-fork
spec:
  podSelector:
    matchLabels:
      actions-ephemeral-runner: "True"
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
      ports:
        - protocol: TCP
          port: 443
```

Apply it.

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/runner-egress created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/runner-egress created
```

#### Step 13: the same requests after the policy

Run the same requests again. The victim and the API server now time out,
which `curl` reports as exit code 28. The request to `api.github.com` still
gets its reply (403 in this recording, as before the policy), and DNS still
resolves.

```bash
kubectl -n $T exec standin -- curl -sS -m 5 -o /dev/null -w 'victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/; echo "exit=$?"
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
victim http=000
command terminated with exit code 28
exit=28
```

```bash
kubectl -n $T exec standin -- curl -sSk -m 5 -o /dev/null -w 'API server http=%{http_code}\n' https://kubernetes.default.svc/version; echo "exit=$?"
```

<!-- gate: output -->
```text
API server http=000
curl: (28) Connection timed out after 5002 milliseconds
command terminated with exit code 28
exit=28
```

```bash
kubectl -n $T exec standin -- curl -sS -m 10 -o /dev/null -w 'api.github.com http=%{http_code}\n' https://api.github.com/zen; echo "exit=$?"
```

<!-- gate: output -->
```text
api.github.com http=403
exit=0
```

```bash
kubectl -n $T exec standin -- getent hosts victim.p18-09-victim.svc.cluster.local | awk '{print "DNS resolves", $2}'
```

<!-- gate: output -->
```text
DNS resolves victim.p18-09-victim.svc.cluster.local
```

Read the API server result with care. The Kubernetes NetworkPolicy
documentation has a caveat that applies here:

> traffic to and from the node where a Pod is running is always allowed,
> regardless of the IP address of the Pod or the node

The same page says that a NetworkPolicy has no effect without a controller
that implements it. The lab cluster has one node and a CNI that enforces
NetworkPolicy, and in that cluster the API server timed out. That is what
the lab saw. It does not show that the API server is blocked everywhere.
Node-local traffic may behave differently on your CNI, and a cluster with
more nodes may behave differently again. Test these requests on your own
CNI before you rely on this step.

The
[NetworkPolicy documentation][netpol-docs] has the full rules.

#### Step 14: two trust levels, side by side

The two runner scale sets are `trusted` and `untrusted`. Each has its own
runner group, namespace and ServiceAccount. The untrusted set is the fork
set. The first command reads the group and scale set names from the
AutoscalingRunnerSet files that `asrs_pod` rendered in step 5.

```bash
for f in trusted untrusted; do grep -E '^  (runnerGroup|runnerScaleSetName):' $f-asrs.yaml | tr -s ' \n' ' '; echo; done
```

<!-- gate: output -->
```text
 runnerGroup: trusted runnerScaleSetName: trusted 
 runnerGroup: untrusted runnerScaleSetName: untrusted 
```

The second reads the namespace, ServiceAccount and token setting from each
rendered template.

```bash
for f in trusted fork; do jq -r '"\(.metadata.namespace): serviceAccount \(.spec.serviceAccountName), automountServiceAccountToken \(.spec.automountServiceAccountToken)"' tmpl-$f.json; done
```

<!-- gate: output -->
```text
p18-09-runners-trusted: serviceAccount trusted-gha-rs-kube-mode, automountServiceAccountToken null
p18-09-runners-fork: serviceAccount untrusted-gha-rs-no-permission, automountServiceAccountToken false
```

The table puts the two sets side by side.

| | Trusted | Fork (untrusted) |
|---|---|---|
| Runner group and scale set | `trusted` | `untrusted` |
| Namespace | `p18-09-runners-trusted` | `p18-09-runners-fork` |
| ServiceAccount | `trusted-gha-rs-kube-mode` | `untrusted-gha-rs-no-permission` |
| `automountServiceAccountToken` | not set (`null` above) | `false` |
| Role | the kube-mode Role: pods, jobs and secrets in its own namespace | none of its own |
| Stand-in reaches the victim, under the policy | no, `curl` exit 28 (step 13) | no, `curl` exit 28 |

The trusted ServiceAccount has a Role, and its template does not turn the
token off, because a Kubernetes-mode runner calls the API with it. The
stand-in Pods of steps 10 to 13 are not that template. They run with no token
in both namespaces, and step 13 measured them. The fork ServiceAccount has no
Role of its own, and its template sets the token to `false`. So a fork job
starts with no token and no Role.

**Do not copy `netpol.yaml` into a Kubernetes-mode namespace as it stands.**
The lab tested it only with the stand-in, which has no token and runs no
hooks. The table row above says what the stand-in reached, not what a real
trusted runner could do. A `kubernetes`-mode runner calls the Kubernetes API
to create its job Pod, and step 13 shows this policy times out the API
server. So a real trusted runner under this policy would need an explicit
egress allow to the API server endpoint. Its job Pods are created by the
runner container hooks, not rendered by the chart, so the lab has no template
for them. If they do not carry the `actions-ephemeral-runner` label, only
`default-deny` selects them, and that allows no DNS and no egress. They would
need DNS and egress rules of their own. The lab did not test any of this, and
it is listed in [Cited, not run](#cited-not-run). It is also why the trusted
level needs its own policy and not a copy of the fork one.

The fork runner is also tested directly against the victim, under the same
policy.

```bash
kubectl -n $F exec standin -- curl -sS -m 5 -o /dev/null -w 'fork runner to victim http=%{http_code}\n' http://victim.p18-09-victim.svc.cluster.local:8080/; echo "exit=$?"
```

<!-- gate: output -->
```text
curl: (28) Connection timed out after 5002 milliseconds
fork runner to victim http=000
command terminated with exit code 28
exit=28
```

```bash
kubectl -n $F exec standin -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1 | head -1'
```

<!-- gate: output -->
```text
ls: cannot access '/var/run/secrets/kubernetes.io/serviceaccount': No such file or directory
```

The fork set is the one to keep small. If a trusted runner needs a rule the
fork set does not get, record that as an exception with a reason and an expiry
date. [Part 05
ch.09](../05-security/09-running-security-on-a-platform-team.md) covers how
that record is kept and how its expiry is enforced.

The pipeline is a separate target. Part 18 [ch.08](08-the-pipeline-as-a-target.md) covers the pipeline as a target. This section
does not repeat the token settings audit. It checks only the runner: what the
stand-in can read, what it can reach, and what the fork set can do.


### Part 2: an org Actions policy and two rulesets as code (steps 15 to 19)

This part sets the rules above the runners: the Actions policy for the whole
organization, and two rulesets, one for `main` and one for release tags. You
write them as Terraform, so a reviewer reads a change as a diff, and a gate
reads the plan before anything is applied.

The limit comes first. The lab does not call GitHub. It runs against a local
Python stand-in for the GitHub API. The Terraform provider resolves the owner
with `GET /orgs/{owner}` when it configures itself, and the lab uses no
credential, so the stand-in is the only endpoint the provider reaches. The lab
proves what the provider sends. It does not prove what GitHub accepts, or that
GitHub enforces the rules the way the plan describes. Read the steps below as
a check of the code, and test the same configuration on a repository you own
before you rely on it.

The stand-in is `mock_github.py`, 72 lines of Python that you extracted in
"Before you start" from the lab script.
It answers the few calls the provider makes, `GET /orgs/example-org` and
`GET /repos/example-org/example-repo`, accepts PUT and POST, and appends each
request it receives, with its body, to `requests.jsonl`. It does not model
GitHub. It listens on `127.0.0.1:8099`. The lab starts it in the background
with `python3 -I mock_github.py 8099 requests.jsonl &`, and stops it after
step 19.

The Terraform is the policy. The provider block points at the stand-in with a
throwaway token, so a stray apply cannot reach a real organization. The org
policy sets `allowed_actions` to `selected`, requires SHA pinning, allows
GitHub-owned actions and one pattern, and leaves the default token read-only.
The two rulesets follow. The branch ruleset requires a review, a code-owner
review, signed commits and a status check, and blocks deletion and force
pushes. The tag ruleset blocks creation, update, deletion and force pushes for
`v*` tags, and requires signed commits. Save this as `tf/main.tf`:

```hcl
terraform {
  required_providers {
    github = {
      source  = "integrations/github"
      version = "6.13.0"
    }
  }
}

variable "sha_pinning_required" {
  type    = bool
  default = true
}

variable "release_app_id" {
  type        = number
  default     = 1
  description = "Placeholder for the numeric ID of the release GitHub App."
}

# A throwaway token and a local base URL: this plan and apply never reach GitHub.
provider "github" {
  owner    = "example-org"
  token    = "not-a-real-token"
  base_url = "http://127.0.0.1:8099/"
}

resource "github_actions_organization_permissions" "policy" {
  enabled_repositories = "all"
  allowed_actions      = "selected"
  sha_pinning_required = var.sha_pinning_required

  allowed_actions_config {
    github_owned_allowed = true
    verified_allowed     = false
    patterns_allowed     = ["step-security/harden-runner@*"]
  }
}

resource "github_actions_organization_workflow_permissions" "token" {
  organization_slug                = "example-org"
  default_workflow_permissions     = "read"
  can_approve_pull_request_reviews = false
}

resource "github_repository_ruleset" "main" {
  name        = "protect main"
  repository  = "example-repo"
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  bypass_actors {
    actor_id    = 5 # the repository admin role
    actor_type  = "RepositoryRole"
    bypass_mode = "pull_request"
  }

  rules {
    deletion            = true
    non_fast_forward    = true
    required_signatures = true

    pull_request {
      required_approving_review_count = 1
      require_code_owner_review       = true
      dismiss_stale_reviews_on_push   = true
    }

    required_status_checks {
      strict_required_status_checks_policy = true
      required_check {
        context = "pipeline / sign"
      }
    }
  }
}

resource "github_repository_ruleset" "release_tags" {
  name        = "protect release tags"
  repository  = "example-repo"
  target      = "tag"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["refs/tags/v*"]
      exclude = []
    }
  }

  bypass_actors {
    actor_id    = var.release_app_id
    actor_type  = "Integration"
    bypass_mode = "always"
  }

  rules {
    creation            = true
    update              = true
    deletion            = true
    non_fast_forward    = true
    required_signatures = true
  }
}
```

The policy gate is a shell script over `jq`. It reads the plan's JSON, so it
judges what apply would do. It fails closed: a plan that is unreadable or
holds no resources exits 2, and any check that does not pass sets the exit
code to 1. Save it as `tf/policy-gate.sh` and make it executable:

```bash
cat > policy-gate.sh <<'SH'
#!/usr/bin/env bash
# usage: policy-gate.sh PLAN.json
plan=$1 rc=0
jq -e '[.resource_changes[]?] | length > 0' "$plan" >/dev/null 2>&1 || { echo "gate: plan unreadable or empty"; exit 2; }
gate() {
  if jq -e "$2" "$plan" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; rc=1; fi
}
gate 'org requires actions pinned to a full commit SHA' \
  '[.resource_changes[] | select(.type=="github_actions_organization_permissions") | .change.after.sha_pinning_required] | length == 1 and all(. == true)'
gate 'org default token is read-only and cannot approve PRs' \
  '[.resource_changes[] | select(.type=="github_actions_organization_workflow_permissions") | .change.after] | length == 1 and all(.default_workflow_permissions == "read" and .can_approve_pull_request_reviews == false)'
gate 'the branch ruleset is active, signed and reviewed' \
  '[.resource_changes[] | select(.type=="github_repository_ruleset" and .change.after.target=="branch") | .change.after] | length >= 1 and all(.enforcement == "active" and .rules[0].required_signatures == true and .rules[0].pull_request[0].required_approving_review_count >= 1 and (.rules[0].required_status_checks[0].required_check | length) >= 1)'
gate 'the tag ruleset blocks creation, update, deletion and force pushes' \
  '[.resource_changes[] | select(.type=="github_repository_ruleset" and .change.after.target=="tag") | .change.after.rules[0]] | length >= 1 and all(.creation and .update and .deletion and .non_fast_forward)'
exit $rc
SH
chmod +x policy-gate.sh
```

#### Step 15: pin the provider and read its schema

`terraform init` installs the GitHub provider, `integrations/github`, at the
version the configuration pins. In this run that is v6.13.0, the latest
release on 2026-12-11 ([release notes][provider-rel]). Run the Terraform
commands from `tf/`.

```bash
terraform init -no-color 2>&1 | grep -E 'Installing|Installed|successfully'
```

<!-- gate: output -->
```text
- Installing integrations/github v6.13.0...
- Installed integrations/github v6.13.0 (signed by a HashiCorp partner, key ID 38027F80D7FD5FB2)
Terraform has been successfully initialized!
```

`terraform validate` then checks the configuration against the schema that
init downloaded. It makes no API call.

```bash
terraform validate -no-color
```

<!-- gate: output -->
```text
Success! The configuration is valid.
```

#### Step 16: a misspelled argument, refused before any request

This step is deliberate. The lab keeps a copy of the configuration in a `bad`
directory with one argument misspelled. `required_signature` is not an
argument. The provider expects `required_signatures`, with an `s`.

```bash
sed 's/required_signatures = true$/required_signature = true/' main.tf > bad.tf.txt
mkdir -p bad && cp bad.tf.txt bad/main.tf && cp .terraform.lock.hcl bad/ 2>/dev/null
(cd bad && terraform init -no-color >/dev/null 2>&1; terraform validate -no-color | head -8)
```

<!-- gate: output -->
```text
Error: Unsupported argument

  on main.tf line 68, in resource "github_repository_ruleset" "main":
  68:     required_signature = true

An argument named "required_signature" is not expected here. Did you mean
"required_signatures"?

Error: Unsupported argument

  on main.tf line 109, in resource "github_repository_ruleset" "release_tags":
 109:     required_signature = true

An argument named "required_signature" is not expected here. Did you mean
"required_signatures"?
```

Both rulesets fail, and each error names its line. Validate stops the change
at the schema, before a plan exists. Nothing reaches the provider, so there is
no request to read for this step. Run validate on every change, before you
make the plan.

#### Step 17: a plan of four resources, and a gate that reads it

The good configuration plans four resources:

- `github_actions_organization_permissions.policy` sets which actions the org
  allows, and turns on `sha_pinning_required`.
- `github_actions_organization_workflow_permissions.token` sets the default
  token permission to read, and stops workflows from approving pull requests.
- `github_repository_ruleset.main` is the branch ruleset, `protect main`.
- `github_repository_ruleset.release_tags` is the tag ruleset,
  `protect release tags`.

The SHA-pinning flag needs the most care. The
[org permissions reference][rest-perm] describes it as "Whether actions must
be pinned to a full-length commit SHA". The
[org settings guide][org-guide] says reusable workflows "can still be
referenced by tag". The provider's own docs describe the same flag as covering
"all actions and reusable workflows", so the two sources differ on reusable
workflows. The lab cannot settle that, because it never reaches GitHub. Test
with a reusable workflow on a repository you own before you rely on either.

Plan the change and save it to a file:

```bash
terraform plan -no-color -out=tfplan | grep -E '^  # |^Plan:'
```

<!-- gate: output -->
```text
  # github_actions_organization_permissions.policy will be created
  # github_actions_organization_workflow_permissions.token will be created
  # github_repository_ruleset.main will be created
  # github_repository_ruleset.release_tags will be created
Plan: 4 to add, 0 to change, 0 to destroy.
```

Then turn the plan into JSON and run the policy gate on it:

```bash
terraform show -json tfplan > plan.json
./policy-gate.sh plan.json; echo "gate exit=$?"
```

<!-- gate: output -->
```text
PASS org requires actions pinned to a full commit SHA
PASS org default token is read-only and cannot approve PRs
PASS the branch ruleset is active, signed and reviewed
PASS the tag ruleset blocks creation, update, deletion and force pushes
gate exit=0
```

The gate reads the output of `terraform show -json`, so it checks the plan
that apply would run, not the source files. It runs the four checks above. A
pipeline that runs the gate stops on a nonzero exit.

#### Step 18: deliberate, SHA pinning turned off, refused by the gate

This step is deliberate. The plan overrides `sha_pinning_required` with
`-var` and sets it to `false`.

```bash
terraform plan -no-color -var sha_pinning_required=false -out=tfplan-bad | grep -E '^Plan:'
```

<!-- gate: output -->
```text
Plan: 4 to add, 0 to change, 0 to destroy.
```

```bash
terraform show -json tfplan-bad > plan-bad.json
./policy-gate.sh plan-bad.json; echo "gate exit=$?"
```

<!-- gate: output -->
```text
FAIL org requires actions pinned to a full commit SHA
PASS org default token is read-only and cannot approve PRs
PASS the branch ruleset is active, signed and reviewed
PASS the tag ruleset blocks creation, update, deletion and force pushes
gate exit=1
```

The plan itself is valid. Terraform plans the same four resources without
error, so `terraform plan` does not catch this change. Only the gate does.
That is why the gate reads the plan, and why it checks this setting on every
run instead of relying on a reviewer to spot one line.

#### Step 19: apply to the stand-in, then read what the provider sent

The good plan is applied to the stand-in. The stand-in logs each request as
one JSON object per line in `requests.jsonl`. From the Terraform directory,
that file is `../requests.jsonl`.

```bash
terraform apply -no-color tfplan | grep -E 'Creation complete|Apply complete'
```

<!-- gate: output -->
```text
github_actions_organization_workflow_permissions.token: Creation complete after 0s [id=example-org]
github_repository_ruleset.release_tags: Creation complete after 3s [id=101]
github_repository_ruleset.main: Creation complete after 4s [id=102]
github_actions_organization_permissions.policy: Creation complete after 5s [id=example-org]
Apply complete! Resources: 4 added, 0 changed, 0 destroyed.
```

List the writes the provider made. The reads (GET) are left out:

```bash
jq -c 'select(.method != "GET") | {method, path}' ../requests.jsonl
```

<!-- gate: output -->
```text
{"method":"PUT","path":"/orgs/example-org/actions/permissions/workflow"}
{"method":"PUT","path":"/orgs/example-org/actions/permissions"}
{"method":"PUT","path":"/orgs/example-org/actions/permissions/selected-actions"}
{"method":"POST","path":"/repos/example-org/example-repo/rulesets"}
{"method":"POST","path":"/repos/example-org/example-repo/rulesets"}
```

The plan lists four resources, but the log holds five writes. The PUT to
`selected-actions` is the fifth. It sets the allow list, and the only place
the Terraform asks for that list is the `allowed_actions_config` block inside
`github_actions_organization_permissions.policy`, so one resource in the plan
becomes two requests. When you review what a change does, read the request log
as well as the plan.

The body of the org policy request:

```bash
jq -c 'select(.method == "PUT" and .path == "/orgs/example-org/actions/permissions") | .body' ../requests.jsonl
```

<!-- gate: output -->
```text
{"allowed_actions":"selected","enabled_repositories":"all","sha_pinning_required":true}
```

`sha_pinning_required` reaches the API as `true`, the value the gate checked.
`allowed_actions` is `selected`. The endpoint takes `all`, `local_only` or
`selected`, and the allow list itself is set by the PUT to `selected-actions`.

The body of the workflow token request:

```bash
jq -c 'select(.method == "PUT" and .path == "/orgs/example-org/actions/permissions/workflow") | .body' ../requests.jsonl
```

<!-- gate: output -->
```text
{"can_approve_pull_request_reviews":false,"default_workflow_permissions":"read"}
```

`read` is the restricted setting. The org settings guide describes it as
"read access for the contents and packages permissions (the restricted
setting)". The approval flag is `false`, so the default token cannot approve
pull requests. That option is off by default for new organizations.

The branch ruleset request:

```bash
jq -c 'select(.method == "POST" and .body.target == "branch") | {name: .body.name, target: .body.target, enforcement: .body.enforcement, bypass_actors: .body.bypass_actors, include: .body.conditions.ref_name.include, rules: [.body.rules[].type]}' ../requests.jsonl
```

<!-- gate: output -->
```text
{"name":"protect main","target":"branch","enforcement":"active","bypass_actors":[{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"pull_request"}],"include":["~DEFAULT_BRANCH"],"rules":["deletion","required_signatures","pull_request","required_status_checks","non_fast_forward"]}
```

The tag ruleset request:

```bash
jq -c 'select(.method == "POST" and .body.target == "tag") | {name: .body.name, target: .body.target, bypass_actors: .body.bypass_actors, include: .body.conditions.ref_name.include, rules: [.body.rules[].type]}' ../requests.jsonl
```

<!-- gate: output -->
```text
{"name":"protect release tags","target":"tag","bypass_actors":[{"actor_id":1,"actor_type":"Integration","bypass_mode":"always"}],"include":["refs/tags/v*"],"rules":["creation","update","deletion","required_signatures","non_fast_forward"]}
```

The check that closes the step passes: the provider sent
`sha_pinning_required` as `true`, and `required_signatures` on both rulesets.

#### What the two rulesets say

`protect main` is `active` and applies to `~DEFAULT_BRANCH`, the default
branch. Its one bypass actor is the repository role with ID 5. The provider's
notes give the role IDs as maintain 2, write 4 and admin 5
([provider ruleset docs][provider-rs]), so 5 is admin. The bypass mode is
`pull_request`. The rulesets reference lists three modes: `always`,
`pull_request` and `exempt` ([REST rulesets][rest-rules]).

`protect release tags` applies to `refs/tags/v*`. It has no `pull_request`
rule, because that rule applies only to a target branch. Its bypass actor is
an Integration with ID 1, in mode `always`, which applies whether or not the
change comes through a pull request. The ID is the `release_app_id` variable's
placeholder default, and no GitHub App with that ID was involved. Replace it
with the numeric ID of the release App you own, and keep this list to the one
App that publishes releases.

The rule types match the names on the [available rules page][avail].
`creation`, `update` and `deletion` are the restrict options,
`non_fast_forward` blocks force pushes, and `required_signatures` requires
signed commits. The `pull_request` rule applies to a target branch only.

The tag half of `required_signatures` is unverified. The [available rules
page][avail] describes "Require signed commits" for a branch only, and the
provider docs for v6.13.0 say that commits pushed to matching branches must
have verified signatures ([provider ruleset docs][provider-rs]). The REST
reference says "matching refs" ([REST rulesets][rest-rules]). The lab proves
that the provider sends the rule on the tag ruleset, and it cannot show that
GitHub applies it to a tag. Treat the rule on `protect release tags` as
untested until you try it on a repository you own, and see [Cited, not
run](#cited-not-run).

> **Warning: a ruleset with `required_signatures` does not accept gitsign
> commits.** The [gitsign README][gitsign] says "GitHub doesn't recognize
> Gitsign signatures as verified at the moment". As of 2026-12-11, a commit
> signed only with gitsign fails `required_signatures`. If your team signs
> with gitsign, decide how commits to the branches this rule covers will be
> signed before you apply it. Otherwise the rule blocks them.

Two dated changes explain the shape of the tag ruleset. GitHub announced the
SHA-pinning policy and action blocking on 2025-08-15
([changelog][sha-cl]). Tag protection rules were sunset on GitHub.com on
2024-08-30 and migrated to tag rulesets ([sunset notice][tag-cl]). Use a tag
ruleset, not a tag protection rule.

To read the live rulesets back with `gh api`, see the query in
[chapter 07.03](../07-delivery/03-cicd-pipeline.md#what-is-still-unproven),
under "What is still unproven". It is not repeated here. That query found one
ruleset on the guide's own repository, `protect main`, with the rules
`deletion` and `non_fast_forward`, and it named the missing review and check
as an open gap. The branch ruleset in this step adds `pull_request`,
`required_signatures` and a required status check on top of the same two
rules. Applying it to a real repository is the step the lab did not take.


### Part 3: signed commits and Argo CD source verification (steps 20 to 30)

Parts 1 and 2 fenced the runner and the repository's settings. Part 3 moves
to the other end of the pipeline: the commits that Argo CD reads and applies.
Anyone who can push to the repository Argo CD watches can change what runs
in the cluster. Argo CD can verify a GnuPG signature on each commit before
it syncs, and a project can say which keys it trusts. This part shows the
check working, and the two ways it refuses a commit.

The check is Argo CD's source integrity verification. It is configured on
an AppProject, and a source that fails the policy stops the Application
from syncing. The
[source integrity docs][argo-source-integrity]
describe the feature, and the
[Git GnuPG page][argo-git-gpg]
describes the policy this lab uses. The older
[GPG verification page][argo-gpg-legacy]
says that mechanism is deprecated and will be removed in the next major
version.

The keys in this lab are throwaway. Nothing here is a real signing identity.
The commands below run from the lab's working directory, the one that holds
`charts/`, `tf/` and the files written so far.

Point GnuPG at a scratch home first, so that the lab's keys never enter your
own keyring and `gpg --list-keys` lists only them. The path is under `/tmp`
because GnuPG puts its sockets in this directory and they need a short path.
`P1809_GPGDIR` remembers the directory this lab made, so that the cleanup
removes that one and never a keyring of yours.

```bash
P1809_GPGDIR=$(mktemp -d /tmp/p1809gpg.XXXXXX) && export GNUPGHOME="$P1809_GPGDIR" && chmod 700 "$P1809_GPGDIR"
```

#### Step 20: two keys, one trusted and one not

The lab makes two GnuPG keys with no passphrase. One is the key the project
will trust. The other goes into Argo CD's keyring, but the project will not
list it. A key in the keyring does not make its commits acceptable. The
project's policy decides which keys count.

```bash
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p18-09 lab signer' rsa3072 sign never 2>/dev/null; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```bash
gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'p18-09 lab other' rsa3072 sign never 2>/dev/null; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```bash
gpg --list-keys --keyid-format long --with-colons 2>/dev/null | awk -F: '/^pub/ {k=$5} /^uid/ {print k, $10}'
```

<!-- gate: output -->
```text
ED788F59070FBB63 p18-09 lab signer
FF73813C4722DEDB p18-09 lab other
```

The first key, `ED788F59070FBB63`, is the trusted one. The second,
`FF73813C4722DEDB`, is the one the project must refuse. Your key IDs will
differ, so read them into variables for the later steps:

```bash
SIGNER=$(gpg --list-keys --with-colons 'p18-09 lab signer' | awk -F: '/^pub/ {print $5}')
OTHER=$(gpg --list-keys --with-colons 'p18-09 lab other' | awk -F: '/^pub/ {print $5}')
```

#### Step 21: three commits, signed, unsigned and signed by the other key

The repository has three commits on `main`. C1 is signed by the trusted key.
C2 is unsigned. C3 is signed by the other key. The repository holds one
ConfigMap, `app/configmap.yaml`, whose `version` the commits change from `v1`
to `v3`. It names no namespace, because the Argo CD Application's destination
sets it.

C2 needs care. On a machine where `commit.gpgsign` is `true`, every ordinary
`git commit` is signed without saying so. The lab commits C2 with
`--no-gpg-sign`, so that a global setting cannot sign it. Check
`git config commit.gpgsign` on your own machine before you rely on a commit
being unsigned. The Git user is `lab` with the email `lab`, because Argo CD
puts the committer into its refusal message, and the lab keeps a real address
out of its transcript.

```bash
mkdir -p repo/app && cd repo
git init -q -b main .
git config user.name lab
git config user.email lab
git config gpg.program gpg
git config user.signingkey "$SIGNER"
cat > app/configmap.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: release
data:
  version: "v1"
YAML
git add app && git commit -q -S -m 'release v1' && C1=$(git rev-parse HEAD)
sed -i 's/"v1"/"v2"/' app/configmap.yaml
git commit -q -a --no-gpg-sign -m 'release v2' && C2=$(git rev-parse HEAD)
sed -i 's/"v2"/"v3"/' app/configmap.yaml
git -c user.signingkey="$OTHER" commit -q -a -S -m 'release v3' && C3=$(git rev-parse HEAD)
```

```bash
git log --format='%h %G? %GK %s'
```

<!-- gate: output -->
```text
99f570c G FF73813C4722DEDB release v3
4402c0e N  release v2
a8b2843 G ED788F59070FBB63 release v1
```

`%G?` shows `G` for a good signature and `N` for none. C1 is `a8b2843`,
C2 is `4402c0e` and C3 is `99f570c`. Each commit is checked with
`git verify-commit`:

```bash
git verify-commit "$C1" 2>&1 | grep -E 'Good signature|BAD' | sed 's/^gpg: //'
```

<!-- gate: output -->
```text
Good signature from "p18-09 lab signer" [ultimate]
```

```bash
git verify-commit "$C2"; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=1
```

Leave the `repo` directory before the next step: `cd ..`.

#### Step 22: serve the repository where Argo CD can reach it

Argo CD's repo server reads Git with go-git. go-git cannot list the refs of a
repository served as plain files over HTTP, and the fetch fails with
`unexpected EOF`. So the lab serves the repository with `git http-backend`,
the smart HTTP backend Git hosting uses, behind a short Python server on the
machine that runs the lab. The server is `git_http.py`, the 55 lines you
extracted in "Before you start". It hands every request to
`git http-backend`, read-only, and the lab pushes to the bare repository directly, so the server never receives
a push. The served repository starts at C1 only. The later steps push the
next commit before each comparison.

```bash
mkdir -p srv
git clone -q --bare repo srv/repo.git
git -C srv/repo.git update-ref refs/heads/main "$C1"
python3 -I git_http.py 8000 "$PWD/srv" &
```

The cluster cannot reach that machine's loopback address. The lab creates a
Service with no selector in the `p18-09-git` namespace, plus an EndpointSlice
that points at the gateway of the Docker network kind created. That needs
Docker on the same host as kind. The gateway's IP is not printed in the lab
output, and this chapter does not print it either. The manifest below holds
`192.0.2.1`, a documentation address, and the last command swaps in the
gateway. The lab script wrote the gateway into an unquoted heredoc instead;
both forms write the same file, and the quoted one lets the guide's admission
gate dry-run the manifest. The repository is then served at a name inside the
cluster, which is the URL the project's policy matches later. The Service and
EndpointSlice carry no Pod, so they hold no Pod fields.

```bash
GW=$(docker network inspect kind | jq -r '.[0].IPAM.Config[] | select(.Gateway | test("^[0-9.]+$")) | .Gateway' | head -1)
cat > git-service.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: git
  namespace: p18-09-git
spec:
  ports:
    - port: 8000
      targetPort: 8000
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: git
  namespace: p18-09-git
  labels:
    kubernetes.io/service-name: git
addressType: IPv4
ports:
  - port: 8000
    protocol: TCP
endpoints:
  - addresses: ["192.0.2.1"]
YAML
sed "s/192\.0\.2\.1/$GW/" git-service.yaml > git-service.out && mv git-service.out git-service.yaml
```

```bash
git ls-remote http://127.0.0.1:8000/repo.git
```

<!-- gate: output -->
```text
a8b2843dfcdcc10f1f00371d3878fc83b94569fc    HEAD
a8b2843dfcdcc10f1f00371d3878fc83b94569fc    refs/heads/main
```

```bash
kubectl apply -f git-service.yaml
```

<!-- gate: output -->
```text
service/git created
endpointslice.discovery.k8s.io/git created
```

#### Step 23: install Argo CD and load both public keys

The lab installs chart `argo-cd` version 10.11.6, pulled by digest. The chart
carries Argo CD v3.5.6. The lab pins the Argo CD image,
`quay.io/argoproj/argocd:v3.5.6`, by its digest, and pins redis by digest too.
The chart's default redis is a tag at `ecr-public.aws.com`, and the lab uses
the Docker Hub image `docker.io/library/redis:8.6.4-alpine` by digest. The
four variables below hold the pinned versions and digests:

```bash
ARGO_CHART=10.11.6
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
ARGO_IMAGE_TAG='v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335'
REDIS_IMAGE_TAG='8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763'
```

The keys go in through the chart's `configs.gpg.keys` value, as ASCII armour
exported with `gpg --export --armor`. The first block writes them to
`keys-values.yaml`. Argo CD stores them in the ConfigMap `argocd-gpg-keys-cm`,
keyed by long key ID. The docs say that once a key is imported, Argo CD will
trust it. The project policy then decides which keys a repository may use.

```bash
{
  echo 'configs:'
  echo '  gpg:'
  echo '    keys:'
  for id in "$SIGNER" "$OTHER"; do
    echo "      $id: |"
    gpg --armor --export "$id" | sed 's/^/        /'
  done
} > keys-values.yaml
```

The second values file keeps what a lab does not need turned off. The local
admin, Dex, notifications and the ApplicationSet controller are off, and the
API server has no replicas, because the lab drives Argo CD with `kubectl`. The
repo server and redis turn token automount off. The namespace
`p18-09-argocd` is labelled `restricted` from step 1, and the chart's Pods are
admitted there and run, as the Pod list below shows.

```bash
cat > argo-values.yaml <<EOF
global:
  image:
    tag: "$ARGO_IMAGE_TAG"
configs:
  cm:
    admin.enabled: false
dex:
  enabled: false
notifications:
  enabled: false
applicationSet:
  replicas: 0
server:
  replicas: 0
repoServer:
  automountServiceAccountToken: false
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: "$REDIS_IMAGE_TAG"
EOF
```

```bash
chart_pull oci://ghcr.io/argoproj/argo-helm/argo-cd "$ARGO_CHART" "$ARGO_CHART_DIGEST"
```

The pull output shows the chart digest:

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
```

```bash
helm install argocd charts/argo-cd-10.11.6.tgz -n p18-09-argocd -f argo-values.yaml -f keys-values.yaml --wait --timeout 8m | head -3
```

<!-- gate: output -->
```text
NAME: argocd
LAST DEPLOYED: Mon Dec 21 22:05:42 2026
NAMESPACE: p18-09-argocd
```

```bash
kubectl -n p18-09-argocd get pods
```

<!-- gate: output -->
```text
NAME                                  READY   STATUS      RESTARTS   AGE
argocd-application-controller-0       1/1     Running     0          14s
argocd-redis-7c66d5bd5f-l76bf         1/1     Running     0          14s
argocd-redis-secret-init-b6tg9        0/1     Completed   0          23s
argocd-repo-server-6bcbb58d84-kc4qs   1/1     Running     0          14s
```

```bash
kubectl -n p18-09-argocd get cm argocd-gpg-keys-cm -o json | jq -r '.data | keys[]'
```

<!-- gate: output -->
```text
ED788F59070FBB63
FF73813C4722DEDB
```

The keyring holds both keys. The policy below allows only one of them.

#### Step 24: the project trusts one key in head mode

The policy sits on the AppProject, under `spec.sourceIntegrity.git`. Each
entry in `policies` names repositories by URL glob (a `!` in front negates a
pattern), and its `gpg` block sets a `mode` and a list of `keys`:

- `none`: no check.
- `head`: verifies the commit, or annotated tag, that the target revision
  points to. Ancestors are not checked.
- `strict`: verifies the revision and every ancestor.

Each key is a long key ID from the keyring in step 23. The older
`signatureKeys` field is deprecated, and as of Argo CD 3.5 it cannot be used
together with source integrity. This lab does not use it.

The file below holds the whole project. The AppProject fences what the
Application may do, beyond the signature policy: one repository, one
destination namespace, no cluster-scoped resources, and ConfigMaps only. The
Application has no `syncPolicy.automated`, on purpose. Without it, Argo CD
does not start a sync when a new commit appears, so every sync in the steps
below is started by hand. The note after step 30 explains why. For the
production version of this, see [07.04](../07-delivery/04-gitops-argocd.md),
which covers manual sync for production. The two NetworkPolicies at the end
deny all traffic in the application namespace and allow only same-namespace
ingress in the Argo CD namespace. Write it with a heredoc, so that `$SIGNER`
and `$GIT_URL` expand:

```bash
GIT_URL=http://git.p18-09-git.svc.cluster.local:8000/repo.git
cat > argo-app.yaml <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: p18-09
  namespace: p18-09-argocd
spec:
  description: Lab project, commits must be signed by one key
  sourceRepos:
    - "http://git.p18-09-git.svc.cluster.local:8000/*"
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p18-09-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ConfigMap
  sourceIntegrity:
    git:
      policies:
        - repos:
            - url: "http://git.p18-09-git.svc.cluster.local:8000/*"
          gpg:
            mode: head
            keys:
              - "$SIGNER"
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: p18-09-app
  namespace: p18-09-argocd
spec:
  project: p18-09
  source:
    repoURL: $GIT_URL
    targetRevision: main
    path: app
  destination:
    server: https://kubernetes.default.svc
    namespace: p18-09-app
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-09-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: same-namespace-only
  namespace: p18-09-argocd
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {}
EOF
```

```bash
kubectl apply -f argo-app.yaml
```

<!-- gate: output -->
```text
appproject.argoproj.io/p18-09 created
application.argoproj.io/p18-09-app created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/same-namespace-only created
```

Three helpers drive the rest of the part. `look COMMIT` asks Argo CD to
compare the repository again, with the `argocd.argoproj.io/refresh=hard`
annotation, and waits until the Application's `status.sync.revision` names the
given commit, whether the comparison passed or was refused. `sync_now` starts
a sync the way `argocd app sync` does, by setting the Application `operation`,
and waits for it to finish. `show` prints the sync state, the conditions and
the ConfigMap's version in the application namespace:

```bash
APP='kubectl -n p18-09-argocd get application p18-09-app -o json'
look() {
  local i
  kubectl -n p18-09-argocd annotate application p18-09-app argocd.argoproj.io/refresh=hard --overwrite >/dev/null
  for i in $(seq 1 30); do
    if $APP | jq -e --arg c "$1" '(.status.sync.revision // "") == $c' >/dev/null 2>&1; then
      echo "compared after about $((i * 3)) s"; return 0
    fi
    sleep 3
  done
  echo "not compared in 90 s"
  return 1
}
sync_now() {
  local t0 i ph
  t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  kubectl -n p18-09-argocd patch application p18-09-app --type merge -p '{"operation":{"sync":{}}}' >/dev/null
  for i in $(seq 1 30); do
    ph=$($APP | jq -r --arg t "$t0" 'if (.status.operationState.startedAt // "") >= $t then .status.operationState.phase else "" end')
    case "$ph" in Succeeded|Failed|Error) break ;; esac
    sleep 3
  done
  $APP | jq -c '.status.operationState | {phase, message}'
}
show() {
  $APP | jq -c '{sync: .status.sync.status, health: .status.health.status, revision: (.status.sync.revision // "none")[0:7], conditions: [.status.conditions[]? | {type, message}]}'
  echo "ConfigMap release version: $(kubectl -n p18-09-app get cm release -o jsonpath='{.data.version}' 2>/dev/null || echo none)"
}
```

#### Steps 25 to 28: C1 syncs, C2 and C3 are refused, C4 syncs in head mode

Each step runs the same four commands: `look` the commit, `show`, `sync_now`,
then `show` again. The output blocks below keep every line the four commands
printed and mark the gaps between commands with `# ...`.

Step 25 is C1, signed by the trusted key. The served repository already
points at it. It syncs, and the ConfigMap the lab deploys says `v1`:

```bash
look "$C1"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Missing","revision":"a8b2843","conditions":[]}
ConfigMap release version: none
# ...
{"phase":"Succeeded","message":"successfully synced (all tasks run)"}
# ...
{"sync":"Synced","health":"Healthy","revision":"a8b2843","conditions":[]}
ConfigMap release version: v1
```

Step 26 is deliberate. C2 is unsigned, and the project is in head mode. Argo
CD refuses to compare it, and the manual sync ends in the `Error` phase. The
ConfigMap stays at `v1`. The lab first pushes C2 to the served repository:

```bash
(cd repo && git push -q ../srv/repo.git "$C2":refs/heads/main 2>&1 | tail -1)
look "$C2"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"4402c0e","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}]}
ConfigMap release version: v1
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"4402c0e","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}]}
ConfigMap release version: v1
```

The key ID is empty because there was no key to report.

Step 27 is deliberate. C3 is signed, but by `FF73813C4722DEDB`, which is in
the keyring and not in the project. The message is different:

```bash
(cd repo && git push -q ../srv/repo.git "$C3":refs/heads/main 2>&1 | tail -1)
look "$C3"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"99f570c","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)"}]}
ConfigMap release version: v1
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)"}
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"99f570c","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)"}]}
ConfigMap release version: v1
```

The two messages differ on purpose. `unsigned (key_id=)` means there was no
signature. `signed with unallowed key` means there was one, and the project
does not list its key. A reader who sees only "the sync failed" cannot tell
which rule refused the commit.

Step 28 makes C4, signed by the trusted key, on top of C2 and C3, and syncs
it. In head mode only the head is checked, so the two bad commits below it
are never looked at. The ConfigMap now says `v4`:

```bash
cd repo
sed -i 's/"v3"/"v4"/' app/configmap.yaml
git commit -q -a -S -m 'release v4' && C4=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
cd ..
look "$C4"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"42b2203","conditions":[]}
ConfigMap release version: v1
# ...
{"phase":"Succeeded","message":"successfully synced (all tasks run)"}
# ...
{"sync":"Synced","health":"Healthy","revision":"42b2203","conditions":[]}
ConfigMap release version: v4
```

This is the gap head mode leaves. Head mode is a reasonable choice only when
the history below the head is already trusted.

#### Step 29: strict mode refuses the same signed head (deliberate)

The lab changes `mode` from `head` to `strict` with a merge patch. The URL and
the trusted key stay the same:

```bash
kubectl -n p18-09-argocd patch appproject p18-09 --type merge -p '{"spec":{"sourceIntegrity":{"git":{"policies":[{"repos":[{"url":"http://git.p18-09-git.svc.cluster.local:8000/*"}],"gpg":{"mode":"strict","keys":["'"$SIGNER"'"]}}]}}}}'
```

<!-- gate: output -->
```text
appproject.argoproj.io/p18-09 patched
```

C5 is signed by the trusted key, on top of the same two bad ancestors. Strict
mode lists both of them, refuses C5, and the ConfigMap stays at `v4`:

```bash
cd repo
sed -i 's/"v4"/"v5"/' app/configmap.yaml
git commit -q -a -S -m 'release v5' && C5=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
cd ..
look "$C5"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"19e307b","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)\nGIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}]}
ConfigMap release version: v4
# ...
{"phase":"Error","message":"ComparisonError: GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)\nGIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"19e307b","conditions":[{"type":"ComparisonError","message":"GIT/GPG: Failed verifying revision 99f570c4c9e543c9c6482fa123c09dc36eb8ca52 by 'lab <lab>': signed with unallowed key (key_id=FF73813C4722DEDB)\nGIT/GPG: Failed verifying revision 4402c0e24d115e25f78f1533abd22bce0afeb283 by 'lab <lab>': unsigned (key_id=)"}]}
ConfigMap release version: v4
```

Strict mode walks the whole history. A signed head is not enough while a bad
commit sits below it.

#### Step 30: a signed seal commit stops strict mode looking behind it

The fix is not to rewrite history. It is a commit that records the earlier
history as reviewed. The seal is signed, made with `--signoff`, and carries
an `Argocd-gpg-seal` trailer with the justification. The
[Git GnuPG docs][argo-git-gpg]
give that form, using `--gpg-sign`, `--signoff` and `--trailer`. Strict mode
stops at the seal and does not look behind it.

```bash
cd repo
git commit -q --allow-empty -S --signoff --trailer='Argocd-gpg-seal: lab review of commits v2 and v3' -m 'seal: history up to v5 reviewed' && C6=$(git rev-parse HEAD)
git push -q ../srv/repo.git main 2>&1 | tail -1
git log --format='%h %G? %s' -3
cd ..
```

The history after the seal, newest first, with `G` marking good signatures:

<!-- gate: output -->
```text
2acd571 G seal: history up to v5 reviewed
19e307b G release v5
42b2203 G release v4
```

The seal's comparison and sync both succeed, and the ConfigMap says `v5`:

```bash
look "$C6"; show; sync_now; show
```

<!-- gate: output -->
```text
compared after about 6 s
# ...
{"sync":"OutOfSync","health":"Healthy","revision":"2acd571","conditions":[]}
ConfigMap release version: v4
# ...
{"phase":"Succeeded","message":"successfully synced (all tasks run)"}
# ...
{"sync":"Synced","health":"Healthy","revision":"2acd571","conditions":[]}
ConfigMap release version: v5
```

The seal does not make C2 or C3 good. It records that someone with the trusted
key reviewed the history up to that point. Treat it like an approval. Anyone
who can sign with the trusted key can write a seal, so the trailer is only as
good as the review behind it.

#### Why the lab's Application has no automated sync

Runs 2 and 3 of this lab used `syncPolicy.automated`, and in both a later
signed commit did not sync. Run 3 printed the Application's operation. When
the first unsigned commit appeared, it stayed `Running` on the refused
revision with the message
`ComparisonError: GIT/GPG: Failed verifying revision <the unsigned commit> ...
Retrying attempt #4`. Run 2 printed no operation state, so only run 3 shows
this message. The automated sync had been started for the refused
revision and kept retrying it, so a later signed commit did not sync. The
manual syncs above avoid this. A signature policy fits a rollout where a
refused revision stops and a person decides what happens next. Test automated
sync with a signature policy on its own before you rely on it. The
transcripts of those two runs are not committed, so this note describes what
the runs showed and cannot be checked against a recording.

For how the AppProject and the root Application anchor trust for what Argo
CD syncs, see [07.04](../07-delivery/04-gitops-argocd.md).

### Cleanup (step 31)

Cleanup removes everything the lab created. It deletes the Application, then
uninstalls both Helm releases. The Argo CD chart keeps its three CRDs on
uninstall, so the lab deletes the CRDs itself:

```bash
kubectl -n p18-09-argocd delete application p18-09-app --wait=false
```

<!-- gate: output -->
```text
application.argoproj.io "p18-09-app" deleted from p18-09-argocd namespace
```

```bash
helm uninstall argocd -n p18-09-argocd --wait --timeout 3m
```

<!-- gate: output -->
```text
These resources were kept due to the resource policy:
[CustomResourceDefinition] applications.argoproj.io
[CustomResourceDefinition] applicationsets.argoproj.io
[CustomResourceDefinition] appprojects.argoproj.io

release "argocd" uninstalled
```

```bash
helm uninstall arc -n p18-09-controller --wait --timeout 3m
```

<!-- gate: output -->
```text
release "arc" uninstalled
```

The lab then deletes the seven namespaces the run created, which are the
controller, the two runner namespaces, the victim, the Git service, Argo CD
and the application namespace:

```bash
kubectl delete ns p18-09-controller p18-09-runners-trusted p18-09-runners-fork p18-09-victim p18-09-git p18-09-argocd p18-09-app --wait=false
```

<!-- gate: output -->
```text
namespace "p18-09-controller" deleted
namespace "p18-09-runners-trusted" deleted
namespace "p18-09-runners-fork" deleted
namespace "p18-09-victim" deleted
namespace "p18-09-git" deleted
namespace "p18-09-argocd" deleted
namespace "p18-09-app" deleted
```

Next the Argo CD and ARC CRDs, selected by API group:

```bash
kubectl get crd -o name | grep -E 'argoproj\.io|actions\.github\.com' | xargs kubectl delete --wait=false
```

<!-- gate: output -->
```text
customresourcedefinition.apiextensions.k8s.io "applications.argoproj.io" deleted
customresourcedefinition.apiextensions.k8s.io "applicationsets.argoproj.io" deleted
customresourcedefinition.apiextensions.k8s.io "appprojects.argoproj.io" deleted
customresourcedefinition.apiextensions.k8s.io "autoscalinglisteners.actions.github.com" deleted
customresourcedefinition.apiextensions.k8s.io "autoscalingrunnersets.actions.github.com" deleted
customresourcedefinition.apiextensions.k8s.io "ephemeralrunners.actions.github.com" deleted
customresourcedefinition.apiextensions.k8s.io "ephemeralrunnersets.actions.github.com" deleted
```

The script then counts what is left. The helper `wait_gone` waits up to 3
minutes for the lab's namespaces to go and prints how many remain:

```bash
wait_gone() {
  local i n
  for i in $(seq 1 60); do
    n=$(kubectl get ns -o name | grep -c p18-09)
    [ "$n" = 0 ] && break
    sleep 3
  done
  echo "p18-09 namespaces left: $n"
}
wait_gone
```

<!-- gate: output -->
```text
p18-09 namespaces left: 0
```

The two `echo` counts below print the leftover CRDs and ClusterRoles. Each
should be zero:

```bash
echo "argoproj and actions.github.com CRDs left: $(kubectl get crd -o name | grep -cE 'argoproj\.io|actions\.github\.com')"
```

<!-- gate: output -->
```text
argoproj and actions.github.com CRDs left: 0
```

```bash
echo "ClusterRoles left from the two charts: $(kubectl get clusterrole -o name | grep -cE 'argocd|arc-gha')"
```

<!-- gate: output -->
```text
ClusterRoles left from the two charts: 0
```

Last, stop the agent that GnuPG started and remove the scratch keyring from
step 20, which holds the two throwaway keys. Both commands name
`P1809_GPGDIR`, not `GNUPGHOME`: in a shell that did not run the start of
Part 3 it is empty, nothing is removed, and your own keyring stays.

```bash
if [ -n "${P1809_GPGDIR:-}" ]; then
  gpgconf --homedir "$P1809_GPGDIR" --kill gpg-agent
  rm -rf "$P1809_GPGDIR"
  unset GNUPGHOME P1809_GPGDIR
fi
```

The run ends with the lab's own summary, `## lab complete: every check
passed`. A zero count only covers the names the lab searched for. Check the
namespaces you created against your own list before you reuse the cluster.

## Cited, not run

The claims below were not run in the lab. Each one is cited to its upstream
source instead, and the links are in the list at the end of the chapter.

- **A real scale set registers and runs a job.** The lab installed the
  controller and rendered the scale-set chart at version 0.15.1. The stand-in
  runner is not a registered runner, because registration needs a GitHub App
  or a PAT and the lab uses no GitHub credential. So no job ran. The
  registration flow and the credentials it needs are in the
  [ARC deploy docs][arc-deploy] and the [authentication docs][arc-auth]. The
  release used is [gha-runner-scale-set-0.15.1][arc-release].

- **Applying the org policy and the rulesets to real GitHub.** The Terraform
  provider sent the organization Actions policy and the repository rulesets to
  a local stand-in. Nothing was applied to GitHub, and GitHub was not asked to
  refuse an unpinned action. The request bodies are described in the REST docs
  for [Actions permissions][rest-perm] and for [rulesets][rest-rules]. The
  [secure-use guide][secure-use] is GitHub's source for the runner advice in
  this chapter. GitHub's [changelog entry][sha-cl] of 2025-08-15 says the
  policy checks for a full commit SHA and that a workflow that uses an action
  that is not pinned fails. That is GitHub's statement, not something the lab
  observed. The fork pull request approval setting is also only cited: the
  `fork-pr-contributor-approval` endpoint takes an `approval_policy` of
  `first_time_contributors_new_to_github`, `first_time_contributors` or
  `all_external_contributors` ([REST reference][rest-perm]), and the lab's
  Terraform does not set it.

- **gitsign signing and GitHub-side `required_signatures`.** Signing with
  gitsign was not run, and neither were Fulcio and Rekor. Whether GitHub
  applies `required_signatures` to a tag is also not shown. The [available
  rules page][avail] and the provider docs describe the rule for a branch
  only, so the rule on the tag ruleset is unverified. The [gitsign
  README][gitsign] says that GitHub does not recognize gitsign signatures as
  verified at the moment. The ruleset rule says that commits pushed to
  matching refs must have verified signatures ([REST rulesets][rest-rules]).
  The [available rules page][avail] names creation, update, deletion and force
  pushes for tags, and describes signed commits for a branch only. GitHub's
  [signature verification page][verify-doc] lists the signature formats it verifies. As things stand, a ruleset with
  `required_signatures` does not accept gitsign commits. The lab signed its
  commits with GnuPG keys for Argo CD instead, in Part 3.

- **Workload identity for runner Pods.** Runner Pods that need cloud access
  would use workload identity. The [GKE concept page][gke-wif] describes how
  the metadata server takes a Kubernetes ServiceAccount token that identifies
  the workload and exchanges it for a short-lived federated access token. The
  lab did not run this: it needs a cloud cluster, and the lab is tier A, on
  kind. For the OIDC trust shape that a CI job uses to reach a
  cloud role, see [14.07][ch-14-07].

- **A Kubernetes-mode runner under the NetworkPolicy.** The lab ran
  `netpol.yaml` against the stand-in only, which has no token and no hooks. A
  `kubernetes`-mode runner has to reach the API server to create its job Pod,
  and the [ARC deploy docs][arc-deploy] say the runner container hooks call
  the Kubernetes APIs to do it. Under the lab's policy the API server timed
  out (step 13), so the trusted namespace needs an explicit egress allow to
  the API server, and the job Pods need DNS and egress rules of their own. That
  policy was not written or run.

- **NetworkPolicy behaviour on other CNIs.** The lab cluster has one node and
  one CNI, and that CNI enforced NetworkPolicy. Other CNIs were not tested.
  The [Kubernetes docs][k8s-netpol] say that a NetworkPolicy has no effect
  without a controller that implements it, and that traffic to and from the
  Pod's own node is always allowed. They are the only source used here for
  other CNIs.

## How it works under the hood

**The controller, the listener and the EphemeralRunner.** ARC runs a
controller in its own namespace. Each scale set is a set of runners that the
controller keeps in step with the jobs GitHub queues for it. The controller
reconciles the `actions.github.com` resources that describe a scale set, and
it creates the runner Pods. The lab's controller ClusterRole covers those
resources, and it also lists and watches Pods, ServiceAccounts, RoleBindings
and Roles, and can patch Roles. That is a broad set of rights for a
controller, so it is worth reading the rendered ClusterRole before you
install the chart.

The listener is the part of a scale set that keeps a long poll open to GitHub.
When GitHub sends a `Job Available` message, the listener raises the desired
replica count of the EphemeralRunnerSet, and the controller creates runner
Pods. Each runner is an EphemeralRunner object, which the controller turns
into one runner Pod and registers with a JIT token. The
[ARC concepts page][arc-concepts] describes this flow. The lab saw the four
CRDs that carry it (step 4), and the release it used is the
[ARC release notes][arc-release]. It did not run a listener, because no scale
set was installed.

**The runner Pod and its JIT configuration.** Runner Pods carry the label
`actions-ephemeral-runner: "True"`, the labels for the scale-set name and
namespace, and `RestartPolicy: Never`. Each Pod reads its just-in-time
configuration from a Secret through an environment variable. A JIT runner made
through the REST API performs at most one job before it is removed
automatically [secure-use guide][secure-use]. The Secret holds that
registration, so treat it as a credential and keep other workloads, and anyone
who can read Secrets, out of the runner namespace. The lab did not create such
a Secret, because no scale set was installed.

The runner image runs as user `runner`, UID 1001, and ends with `USER runner`.
Its `docker` group has GID 123. The lab ran the runner image under the
baseline, with its command replaced by a stand-in. The stand-in ran as
UID 1001, had no service account token directory, could write under `_work`
(an `emptyDir`), and could not write to `/home/runner` because the root
filesystem was read-only. It printed the
runner version 2.338.1.

**The Kubernetes-mode Role.** In `kubernetes` container mode the chart renders
a ServiceAccount, a Role and a RoleBinding named after the scale set with the
suffix `-gha-rs-kube-mode`. The Role grants these rights in the runner
namespace only:

- `pods`: get, list, create, delete
- `pods/exec`: get, create
- `pods/log`: get, list, watch
- `jobs`: get, list, create, delete
- `secrets`: get, list, create, delete

These rights are real, not defaults to trim. In this mode the runner creates
a job Pod through the Kubernetes API, so it needs `pods`, `pods/exec`, `jobs`
and `secrets` in the namespace where that Pod runs. The lab asked the API
server what the ServiceAccount could do. It could create Pods and get
Secrets in its own namespace. It could do neither in another namespace or in
`kube-system`. The no-permission ServiceAccount could do neither.

The practical point is that a job running in this mode can read every Secret
in the runner namespace. Keep that namespace free of anything else.

**Why DinD means a privileged container.** The chart's `dind` mode renders
three things. It adds an `init-dind-externals` init container, a `dind` native
sidecar that uses the image `docker:dind`, and it sets `DOCKER_HOST` on the
runner. The `dind` container runs with `securityContext.privileged: true`. The
image is referenced by tag, not by digest. The Docker daemon requires root
unless it runs rootless [Docker security notes][docker-security]. The
privileged flag is what lets the DinD container run that daemon inside the
Pod.

The lab's `restricted` namespace refused the chart's DinD template in a
server dry run. It gave three reasons: the `dind` container is privileged,
both `init-dind-externals` and `dind` allow privilege escalation, and both
keep unrestricted capabilities. Restricted is the level that refuses this
template, and the refusal is the control working.

**Why `docker.sock` means host root.** A Pod that mounts the host's
`/var/run/docker.sock` gets the Docker daemon's API. Docker's guidance says
that only trusted users should be allowed to control the daemon, and that a
container with a shared host directory can alter the host filesystem without
restriction [Docker security notes][docker-security]. A process that can call
the daemon can ask it to start a container with the host filesystem mounted,
so the socket gives host root. Docker's post-install notes say the same about
the `docker` group: it grants root-level privileges [Docker post-install
notes][docker-postinstall].

The lab's `restricted` namespace refused a Pod that mounted the socket. The
refusal came from the `hostPath` volume type, which restricted does not
allow.

**How PSA restricted evaluates templates.** Pod Security Admission checks the
Pod spec at admission time against the level the namespace is labelled with
[Pod Security Standards][pss]. The lab used server dry runs to send the
chart's templates into a namespace labelled `restricted`. Two points follow
from the DinD result:

- Init containers are checked too. The DinD template was refused because of
  `init-dind-externals` as well as the `dind` container.
- One container that fails the check refuses the whole Pod.

The hardened `kubernetes`-mode template and the fork template both passed the
same dry run. A template that is hardened once and then changed in a values
file needs the same dry run again. Run it in CI.

**NetworkPolicy is additive and needs a supporting CNI.** Network policies do
not conflict with each other. They are additive, so a Pod gets the union of
what every policy allows [Kubernetes NetworkPolicy docs][k8s-netpol]. Without
a CNI that enforces NetworkPolicy, the objects have no effect [Kubernetes
NetworkPolicy docs][k8s-netpol].

A default-deny policy selects every Pod and lists no allows, so a runner
needs two explicit allows: DNS, and HTTPS to the internet with the private
ranges cut out. The lab did not run the policy without the DNS rule, so what
happens then is Kubernetes' documented behaviour, not an observation.

The Kubernetes docs say that traffic to and from the node is always allowed,
whatever the IP block. In this one-node lab, the request to the API server
still timed out under the policy (step 13). The chapter reports that
observation as it was seen. Test the policy on your own CNI, and do not
assume the node exception either way.

**How Argo CD verifies GPG.** Argo CD's source integrity verification is set
in the AppProject under `spec.sourceIntegrity`. The lab used Argo CD v3.5.6
[Argo CD source integrity docs][argo-source-integrity]. Each policy names
repositories by URL, with a glob, and `!` negates a match. It sets `gpg.mode`
to `none`, `head` or `strict`, and it lists key IDs. Each repository has one
policy.

The keys live in the ConfigMap `argocd-gpg-keys-cm`, keyed by key ID. Once a
key is imported, Argo CD trusts it, so a key in the keyring is not the same
as a key in the project policy. The lab showed this: a commit signed by a key
that was in the keyring but not in the project policy was refused.

The two modes check different things. `head` verifies the commit or annotated
tag that the target revision points to. `strict` verifies the revision and
every ancestor [Argo CD Git GnuPG docs][argo-git-gpg]. The lab showed the gap
between them: `head` synced a signed head on top of two bad commits, and
`strict` refused the same kind of head until a signed seal commit covered the
history. The seal is only as good as the review behind it, so treat it as a
review record.

Run 1 of the lab found that Argo CD's Git library could not list refs from a
plain-file HTTP server, so the lab serves its repository over Git smart HTTP.
It did not test any other transport.

## Production notes

**Separate runner groups, namespaces and ServiceAccounts per trust level.**
GitHub's secure-use guide says that runner groups limit the scope of a
compromise [secure-use guide][secure-use]. Give each trust level its own
runner group, scale set, namespace and ServiceAccount. A runner for trusted
internal repositories should not share any of those with a runner that serves
other repositories. The ARC docs say to run runner Pods in a different
namespace from the controller [ARC deploy guide][arc-deploy].

GitHub says that self-hosted runners "should almost never be used for public
repositories" [secure-use guide][secure-use]. If a repository is public,
prefer a hosted runner.

**Fork and untrusted workflows get the no-permission set.** A scale set with
no container mode renders a `-gha-rs-no-permission` ServiceAccount, and it has
no Role of its own. Use that set for any scale set that runs fork or otherwise
untrusted workflows. The lab's no-permission ServiceAccount could not create
Pods or read Secrets.

On the GitHub side, set fork pull request approval to "Require approval for
all external contributors" [org Actions settings guide][org-limit], and set
default workflow permissions to the restricted setting, which is read access
for the contents and packages permissions. The lab's Terraform sets the second
and not the first, so the approval setting is cited, not run.

**Pin the runner image, controller image and charts by digest.** Pin each one
by digest, with the tag in a comment, and have the install compare the digest
the registry returns with the pinned one, as `chart_pull` does in step 2. The
digests the lab checked are in the Lab header and in the shell variables of
Part 1. The runner image moves: the lab pinned 2.338.1, and 2.339.0 was the
latest tag on 2026-12-11, so a pin needs a scheduled bump.

The chart's `dind` mode uses `docker:dind` by tag, so it is not pinned by
default. That is one more reason to avoid DinD.

The controller chart's default `podSecurityContext`, `securityContext` and
`resources` values are empty. The controller image is built on
`gcr.io/distroless/static:nonroot` and ends with `USER 65532:65532`, but the
chart does not set that for you. Set the controller's security context to the
baseline in its own namespace.

**Use workload identity, not long-lived cloud keys.** A runner that needs
cloud access should get a short-lived federated token through workload
identity [GKE workload identity][gke-wif], not a key stored in a Secret. The
trust policy should name the exact identity it accepts. For the trust-policy
shape, see [14.07][ch-14-07].

**Prefer a GitHub App to a PAT for scale-set registration.** ARC accepts a
GitHub App, a classic PAT or a fine-grained PAT [ARC authentication
docs][arc-auth]. The permissions each one needs are listed under Trust levels.
A PAT is a person's credential, so a GitHub App is the better choice at scale,
because it does not depend on one account. Keep the App's scope to the runners
it manages.

**Commit the Terraform gate in CI.** `terraform validate` caught a misspelled
argument before any request was sent, and the policy gate failed a plan that
turned `sha_pinning_required` off, with exit status 1, while `terraform plan`
itself passed. Commit the gate to the repository and run it in CI on every
change to the Terraform. Fail the pipeline on its exit status. The guide's
Terraform chapters pin Terraform 1.14.8, and the GitHub provider this chapter
was checked against is v6.13.0 [provider v6.13.0 release][tf-provider].

**Exceptions with dates.** A control that this chapter sets aside, such as a
scale set that runs DinD or a PAT that has not yet moved to a GitHub App, goes
in the one exceptions registry. Each entry needs a reason, its chapter and an
expiry within 12 months. [05.09][ch-05-09] covers how the expiry is enforced.

**The pipeline as the target.** The gates in this chapter are meant to run on
every change, in the pipeline that [chapter 18.08](08-the-pipeline-as-a-target.md) describes. Treat the CI wiring
above as the target shape, not a finished pipeline.

**Legacy GPG verification is going away.** Argo CD's legacy GPG verification
page says the feature is deprecated and will be removed in the next major
version [legacy GPG verification page][argo-gpg-legacy]. Source integrity
verification replaces it [Argo CD source integrity
docs][argo-source-integrity]. Use `strict` where the history must be trusted,
because the lab showed that `head` accepts a signed head over unsigned
ancestors.


## Quick Reference

These are the commands and values the lab proved. The output blocks are copied
from the lab transcript. `T` is the trusted runner namespace and `F` is the
fork set's namespace.

### What a runner ServiceAccount may do

The Kubernetes-mode runner gets a namespaced Role from the chart. List its
rules:

```bash
kubectl -n $T get role trusted-gha-rs-kube-mode -o json | jq -r '.rules[] | "\(.resources | join(",")): \(.verbs | join(","))"'
```

<!-- gate: output -->
```text
pods: get,list,create,delete
pods/exec: get,create
pods/log: get,list,watch
jobs: get,list,create,delete
secrets: get,list,create,delete
```

Ask the API server what the ServiceAccount may do. `--as` lets you ask
for a ServiceAccount without its token.

```bash
kubectl auth can-i create pods -n $T --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
yes
```

```bash
kubectl auth can-i create pods -n p18-09-victim --as=system:serviceaccount:$T:trusted-gha-rs-kube-mode
```

<!-- gate: output -->
```text
no
```

The Role reaches pods in the runner's own namespace and nowhere else. The fork
set's ServiceAccount has no Role, so the same question returns no:

```bash
kubectl auth can-i get secrets -n $F --as=system:serviceaccount:$F:untrusted-gha-rs-no-permission
```

<!-- gate: output -->
```text
no
```

### The NetworkPolicy for runner Pods

The policy has two objects, `default-deny` and `runner-egress`:

- `default-deny` allows no egress from the runner Pods.
- `runner-egress` adds DNS, so names still resolve, and HTTPS on 443 to
  `0.0.0.0/0`, with `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` and
  `169.254.0.0/16` excepted.

Policies are additive. Read the policy as allows on top of a deny, then test
the result with a request.

This is the fork level's policy. The lab tested it with a stand-in that has no
token. A `kubernetes`-mode runner needs an explicit egress allow to the API
server, so do not copy it to the trusted namespace unchanged.

### Gate a Terraform plan before apply

Write the plan to a file, convert it to JSON, and run the policy gate on it:

```bash
terraform show -json tfplan > plan.json
```

```bash
./policy-gate.sh plan.json; echo "gate exit=$?"
```

<!-- gate: output -->
```text
PASS org requires actions pinned to a full commit SHA
PASS org default token is read-only and cannot approve PRs
PASS the branch ruleset is active, signed and reviewed
PASS the tag ruleset blocks creation, update, deletion and force pushes
gate exit=0
```

A plan with `sha_pinning_required` set to `false` failed this gate with exit 1.

### Require source integrity in an Argo CD AppProject

The AppProject names the repositories, the GnuPG mode and the trusted key IDs.
The lab set strict mode with this patch. The fragment below shows the same
field's shape:

```yaml
spec:
  sourceIntegrity:
    git:
      policies:
        - repos:
            - url: http://git.p18-09-git.svc.cluster.local:8000/*
          gpg:
            mode: strict              # head or strict
            keys:
              - <key ID of the trusted signer>
```

```bash
kubectl -n p18-09-argocd patch appproject p18-09 --type merge -p '{"spec":{"sourceIntegrity":{"git":{"policies":[{"repos":[{"url":"http://git.p18-09-git.svc.cluster.local:8000/*"}],"gpg":{"mode":"strict","keys":["'"$SIGNER"'"]}}]}}}}'
```

<!-- gate: output -->
```text
appproject.argoproj.io/p18-09 patched
```

Argo CD trusts a key once it is in the `argocd-gpg-keys-cm` ConfigMap, but the
policy's `keys` list must name it too. Source:
[Argo CD source integrity for Git GnuPG][argo-gpg].

### Seal a reviewed history

A seal is a signed commit whose trailer says the earlier history was reviewed.
The upstream form is:

`git commit --signoff --gpg-sign --trailer="Argocd-gpg-seal: <justification>"`

Source: [Argo CD source integrity for Git GnuPG][argo-gpg]. The lab's seal was
the signed head `2acd571`, and strict mode synced it.

### Force a refresh

Argo CD also refreshes on a poll. To compare the revision now, set the
annotation `argocd.argoproj.io/refresh` to `hard` on the Application. The name
is the one Argo CD's application docs give.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **Why does `restricted` refuse the Docker-in-Docker template, and what are
   the three violations?**
    <details><summary>Show answer</summary>

    The DinD template needs a privileged daemon. The violations are: the `dind`
    container sets `privileged: true`; the `init-dind-externals` and `dind`
    containers do not set `allowPrivilegeEscalation: false`; and the same two
    containers do not drop capabilities. Do not lower the namespace to fit the
    template. Use the Kubernetes-mode template, which `restricted` admits.

    </details>

2. **Why is a Pod that mounts `docker.sock` as good as host access?**
    <details><summary>Show answer</summary>

    The socket is the Docker daemon's control API, and the daemon requires root
    unless it runs rootless. Docker's guidance says "only trusted users should
    be allowed to control your Docker daemon", and that sharing a host
    directory lets a container alter the host filesystem without restriction.
    Whoever reaches the socket can ask the daemon for such a container. The
    lab's `restricted` namespace refused the `docker-sock` Pod for its
    `hostPath` volume. For the baseline, see [Part 05 ch.02][ch05-02].

    </details>

3. **After default-deny, which requests still worked in the lab, and what did
   the policy have to allow for that?**
    <details><summary>Show answer</summary>

    `api.github.com` still replied (HTTP 403 in the recording, the same as before
    the policy) and the victim's name still resolved.
    The victim in the other namespace and the API server both timed out with
    curl exit 28. Default-deny selects every Pod and allows nothing, so the
    policy has to name each allow: DNS to `kube-dns`, and TCP 443 to the
    internet with the private and link-local ranges excepted. The lab did not
    run the policy without the DNS rule, so what happens then is Kubernetes'
    documented behaviour and was not observed.

    </details>

4. **What do the NetworkPolicy docs say about node traffic, and what does that
   mean for the API server result?**
    <details><summary>Show answer</summary>

    The docs say IP block rules always allow traffic to and from the node where
    a Pod runs. The lab's stand-in still timed out on the API server, and the
    transcript does not show whether that address sits on the node, so the
    docs alone do not explain the timeout. Test the API server path on your own
    cluster and CNI. The docs also warn that a NetworkPolicy "will have no
    effect" without a controller that implements it. Source:
    [Kubernetes NetworkPolicy][k8s-netpol].

    </details>

5. **A teammate says the plan passed, so the change is safe to apply. What
   does the lab show against that?**
    <details><summary>Show answer</summary>

    With `sha_pinning_required` set to `false`, `terraform plan` still planned
    the same four resources without error. Only the policy gate, which reads
    the plan's JSON, failed it with exit 1. A valid plan is not a safe plan, so
    the gate belongs in CI beside `terraform validate`. The lab ran this
    against a local stand-in, so it shows what the provider sends, not what
    GitHub accepts.

    </details>

6. **Why did head mode sync C4 but strict mode refuse C5, and what does the
   seal commit change?**
    <details><summary>Show answer</summary>

    Head mode checks only the commit the revision points to. C4 is signed by
    the trusted key, so it synced, even though commits beneath it were unsigned
    or signed by an unlisted key. Strict mode checks every ancestor, so C5,
    which sits on top of those commits, was refused. The seal is a signed
    commit with the `Argocd-gpg-seal` trailer, which tells strict mode to stop
    looking behind it. It does not rewrite history, so the bad commits remain.
    The seal is a review record, not a fix.

    </details>

7. **Why does a gitsign commit not satisfy a ruleset's `required_signatures`?**
    <details><summary>Show answer</summary>

    The rule accepts only commits that GitHub marks as verified. GitHub does not
    recognise gitsign signatures, because the Sigstore root is not in its trust
    store, and checking a gitsign signature needs Rekor. The lab did not run
    gitsign, so test this on your own repository. Sources:
    [gitsign README][gitsign], [GitHub commit signature verification][gh-sig].

    </details>

## Further reading

- [ARC: deploy runner scale sets][arc-deploy]
- [ARC: secure use of self-hosted runners][arc-secure]
- [ARC release gha-runner-scale-set-0.15.1][arc-release]
- [Docker: security][docker-sec]
- [Docker: Linux post-installation steps][docker-post]
- [REST API: organization Actions permissions][rest-actions]
- [REST API: repository rules][rest-rules]
- [Disabling or limiting GitHub Actions for your organization][gh-org-actions]
- [GitHub changelog: action blocking and SHA pinning][gh-pinning]
- [Terraform provider for GitHub: repository ruleset][tf-ruleset]
- [gitsign README][gitsign]
- [Argo CD source integrity][argo-si]
- [Argo CD source integrity for Git GnuPG][argo-gpg]
- [Kubernetes NetworkPolicy][k8s-netpol]
- [Part 05 ch.02: pod security][ch05-02]
- [Part 05 ch.09: running security on a platform team][ch05-09]
- [Part 07 ch.03: CI/CD pipeline][ch07-03]
- [Part 07 ch.04: GitOps with Argo CD][ch07-04]
- [Part 18 ch.08](08-the-pipeline-as-a-target.md)

[arc-auth]: https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/authenticate-to-the-api
[arc-concepts]: https://docs.github.com/en/actions/concepts/runners/actions-runner-controller
[arc-deploy]: https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/deploy-runner-scale-sets
[arc-dockerfile]: https://github.com/actions/actions-runner-controller/blob/gha-runner-scale-set-0.15.1/Dockerfile
[arc-release]: https://github.com/actions/actions-runner-controller/releases/tag/gha-runner-scale-set-0.15.1
[arc-secure]: https://docs.github.com/en/actions/reference/security/secure-use
[argo-git-gpg]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/source-integrity-git-gpg.md
[argo-gpg-legacy]: https://argo-cd.readthedocs.io/en/stable/user-guide/gpg-verification/
[argo-gpg]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/source-integrity-git-gpg.md
[argo-si]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/source-integrity.md
[argo-source-integrity]: https://github.com/argoproj/argo-cd/blob/v3.5.6/docs/user-guide/source-integrity.md
[avail]: https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets
[ch-05-09]: ../05-security/09-running-security-on-a-platform-team.md
[ch-14-07]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[ch05-02]: ../05-security/02-pod-security.md
[ch05-09]: ../05-security/09-running-security-on-a-platform-team.md
[ch07-03]: ../07-delivery/03-cicd-pipeline.md
[ch07-04]: ../07-delivery/04-gitops-argocd.md
[docker-post]: https://docs.docker.com/engine/install/linux-postinstall/
[docker-postinstall]: https://docs.docker.com/engine/install/linux-postinstall/
[docker-sec]: https://docs.docker.com/engine/security/
[docker-security]: https://docs.docker.com/engine/security/
[gh-org-actions]: https://docs.github.com/en/organizations/managing-organization-settings/disabling-or-limiting-github-actions-for-your-organization
[gh-pinning]: https://github.blog/changelog/2025-08-15-github-actions-policy-now-supports-blocking-and-sha-pinning-actions/
[gh-sig]: https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification
[gitsign]: https://github.com/sigstore/gitsign/blob/main/README.md
[gke-wif]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[netpol-docs]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[org-guide]: https://docs.github.com/en/organizations/managing-organization-settings/disabling-or-limiting-github-actions-for-your-organization
[org-limit]: https://docs.github.com/en/organizations/managing-organization-settings/disabling-or-limiting-github-actions-for-your-organization
[provider-rel]: https://github.com/integrations/terraform-provider-github/releases/tag/v6.13.0
[provider-rs]: https://github.com/integrations/terraform-provider-github/blob/v6.13.0/docs/resources/repository_ruleset.md
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[rest-actions]: https://docs.github.com/en/rest/actions/permissions
[rest-perm]: https://docs.github.com/en/rest/actions/permissions
[rest-rules]: https://docs.github.com/en/rest/repos/rules
[run6]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50907926175
[secure-use]: https://docs.github.com/en/actions/reference/security/secure-use
[sha-cl]: https://github.blog/changelog/2025-08-15-github-actions-policy-now-supports-blocking-and-sha-pinning-actions/
[tag-cl]: https://blog.github.com/changelog/2024-05-29-sunset-notice-tag-protections/
[tf-provider]: https://github.com/integrations/terraform-provider-github/releases/tag/v6.13.0
[tf-ruleset]: https://github.com/integrations/terraform-provider-github/blob/v6.13.0/docs/resources/repository_ruleset.md
[verify-doc]: https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification
