# Secrets practice: the developer side and leak response

> How a secret stays out of Git and images, and what to do, in order, when one
> gets out. The lab adopts scanners on a legacy repository with baselines,
> backs a skippable hook with a server-side check, sweeps full history, builds
> an image with a secret mount, runs a leak response on a real ServiceAccount
> token (live check, blast radius, revoke, history rewrite, rotate), shows
> where values leak in `kubectl describe` and logs, and compares Reloader with
> a restart.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted and
ran in about 2 minutes 13 seconds on a runner)

**Prerequisites:** [07.03](../07-delivery/03-cicd-pipeline.md): the `secrets`
stage, the pre-commit step and `make-history.sh` ·
[05.04](../05-security/04-secrets-and-cluster-hardening.md): a Secret at rest,
and an environment variable against a mounted file ·
[05.02](../05-security/02-pod-security.md): the baseline's fields and the
`restricted` level · [00.02](../00-foundations/02-containers-and-images.md):
reading image layers with `docker history` ·
[Part 03 ch.02](../03-config-and-storage/02-secrets.md): base64 is not
encryption

**You'll know after this:**

- adopt a secret scanner on a legacy repository with a gitleaks or
  detect-secrets baseline, so only new findings fail
- say why a pre-commit hook is not a gate, and what backs it up: push
  protection, a server-side hook and a scheduled sweep
- order a leak response: prove the credential live, size the blast radius,
  revoke at the source, check its use in the provider's audit logs, rotate
  what it could read, then decide on a history rewrite
- choose between `git filter-repo --invert-paths` and `--replace-text`, and
  say what neither reaches: forks, clones, cached views and `refs/pull/*`
- pass a secret to a build with `RUN --mount=type=secret`, and prove with
  `docker history` and a layer scan that it is not in the image
- find where a value leaks in `kubectl describe`, `get -o yaml` and logs, and
  scan that output
- choose between Reloader and `kubectl rollout restart` for a rotated Secret
- build a secret inventory from the cluster

<!-- tags: devsecops, secrets, secret-scanning, push-protection, gitleaks, detect-secrets, git-filter-repo, buildkit, reloader, leak-response, cwe-798 -->

## Why this exists

Part 07 adds a secrets stage to the pipeline.
[07.03](../07-delivery/03-cicd-pipeline.md) also adds a pre-commit hook that
scans staged files for secrets. That chapter describes the hook as a
convenience, and it notes that `git commit --no-verify` skips it. A hook on
one laptop is the first check. It is not the last one.

No chapter in the guide covers what happens after a secret gets past that
hook. Four gaps matter here:

- Nothing refuses a push that carries a secret at the remote. The guide has
  no push protection and no server-side check.
- Nothing shows how to adopt a scanner on a repository that already has
  findings in its history. A legacy baseline is the missing step.
- Nothing sets the order of a leak response, or says when a history rewrite
  is the right call.
- Nothing shows the places a value leaks after it is deployed: a build layer,
  `kubectl describe`, logs, and a running Pod that never rereads a rotated
  Secret. Nothing shows what restarts that Pod either. Reloader, which rolls
  Deployments when a Secret or ConfigMap changes, appears only in notes, in
  chapters [11.05][11-05] and [15.05][15-05].

The weakness behind most of this is [CWE-798, Use of Hard-coded
Credentials][cwe798]. The entry defines it as "The product contains
hard-coded credentials, such as a password or cryptographic key." It has an
inbound form, where the product checks the credentials it receives against a
hard-coded set, and an outbound form, where the product hard-codes the
credentials it uses to reach another system. CWE-798 is a member of the CWE
Top 25 views for 2019 to 2024. It is not on the [2025 Top 25 page][cwe2025],
so this chapter cites it as a definition, not as a ranking. This chapter is
the practice for that weakness.

Hard-coding is the root cause, and the fix does not live in your repository.
The controls below cover the path from a developer's machine to a running
Pod, and the response when a value has already travelled along that path.
Part 18 owns this practice. Chapters 05.04 and 07.03 own the controls it
leans on, so this chapter links to them and does not repeat them.

## Mental model

A credential goes through eight stages. It is written, committed, pushed,
built, deployed, logged, rotated and revoked. At each stage it can be copied
somewhere it should not be. The controls in this chapter sit on those stages,
and the threats table below says which stage each one covers.

**Once a credential has left your machine, the fix is at the provider. The
scan, the rewrite and the baseline are about the next one.** Revoking the
credential is what stops the copies from working. A scan or a rewrite cleans
the record, but it does not make this leak safe. GitHub's secret scanning
guide says the same thing:

> While you can also remove secrets from your Git history, this is
> time-intensive and often unnecessary if you've already revoked the
> credential.

Source: [About secret scanning][scanning].

That gives the order of a response. Check whether the credential still works.
Find out what it can reach. Revoke it, check the provider's audit log, and
rotate whatever it could read. Then decide whether to rewrite history,
knowing that a rewrite does not reach everything. GitHub's removal
guide says that commits in forks "will continue to be accessible there", and
that you "cannot remove sensitive data from other users' clones". The same
guide starts with the revoke: "first revoke or rotate the secret". Source:
[Removing sensitive data from a repository][removal].

The developer's share of this is small and mechanical. A hook, a baseline
file, a build flag and a habit with kubectl output are all it takes. None of
them replaces the revoke. Each one makes a revoke rarer, and each one limits
what a leaked value can reach.

## Threats and controls

The threats below are the ways a secret reaches a place it should not. The
Shown at column gives the lab step that demonstrates the control in the
sections that follow. The last column says where the topic goes deeper.

| Threat | Control this chapter teaches | Shown at | Where it goes deeper |
|---|---|---|---|
| Hook skipped with `git commit --no-verify` | The pre-commit hook stops a staged token, and the server checks the push too | Steps 14-15 | [07.03](../07-delivery/03-cicd-pipeline.md) |
| Secret pushed to the remote | GitHub push protection (cited, not run), and a pre-receive hook as a local stand-in | Step 16 | [Push protection](#push-protection-secret-scanning-alerts-and-the-bypass-flow) |
| Legacy findings block adoption | Record today's findings in a baseline, commit it, and fail only on new ones | Steps 5-11 | [Baselines](#baselines-for-a-legacy-repository) |
| History nobody scans | Sweep every commit with `gitleaks git` and write SARIF | Step 20 | [07.03](../07-delivery/03-cicd-pipeline.md) |
| Live key while rewriting | Check that the key is live, size its reach, revoke it, then decide on a rewrite | Step 32 | Detection and response drills, [18.12](12-detection-engineering-and-response-drills.md) |
| Rewrite misses forks and clones | Assume old commits survive elsewhere, and rotate anyway | Step 35 | [GitHub removal guide](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository) |
| Build secret in an image layer | `RUN --mount=type=secret`, never a build argument or an `ENV` | Steps 22-25 | [00.02](../00-foundations/02-containers-and-images.md), [Docker build secrets](https://docs.docker.com/build/building/secrets/) |
| Value in `describe` or logs | Reference Secrets with `secretKeyRef`, and scan kubectl output | Steps 40-43 | [05.04](../05-security/04-secrets-and-cluster-hardening.md) |
| Rotated Secret not read | Volume updates arrive eventually, env vars need a restart, and Reloader rolls Deployments | Steps 37-38, 47-48 | [15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) |
| CI masking not guaranteed | Treat log redaction as best effort, and keep values out of output at the source | Not shown in the lab | [18.08](08-the-pipeline-as-a-target.md) |

The rest of the chapter takes these rows in order. Each section shows its
control working, or the failure the control prevents. A step that shows a
failure is labelled as a deliberate action.

## Diagrams

A secret can reach a repository, a registry and a running Pod at several
points. No single check covers them all. The first diagram shows the layers a
secret passes, and which of them a developer can skip. The second is the
order to follow once a secret has leaked.

### The layers a secret passes (Mermaid)

```mermaid
flowchart LR
  A["Editor and pre-commit hook<br/>(a developer can skip it)"] --> B["git push"]
  B --> C["Server-side check<br/>push protection or a pre-receive hook<br/>(a developer cannot skip it)"]
  C --> D["CI scan<br/>the 07.03 secrets stage"]
  D --> E["Scheduled sweep<br/>history on every branch"]
  E --> F["Image build<br/>secret mount, not a build argument"]
  F --> G["Running Pod and its logs<br/>env vars, describe output, log lines"]
```

The editor and the pre-commit hook run first, on the author's machine. They
are the cheapest check and the easiest one to skip. The `--no-verify` flag on
`git commit` bypasses the `pre-commit` and `commit-msg` hooks
([git-commit](https://git-scm.com/docs/git-commit),
[githooks](https://git-scm.com/docs/githooks)). A local hook is a convenience
for the careful author, not a control. The gitleaks README also says the
pre-commit framework skips its gitleaks hook when the commit command is
prefixed with `SKIP=gitleaks` ([gitleaks
README](https://github.com/gitleaks/gitleaks/blob/v8.30.1/README.md)).

The server-side check is the first layer the whole team shares. On GitHub that
is push protection, covered below. The lab uses a pre-receive hook on its own
Git server as a stand-in for it. A pre-receive hook runs once per push, and a
non-zero exit refuses every ref in the push. In the recorded run the
client-side hook refused a staged token, `git commit --no-verify` committed it
anyway, and the pre-receive hook declined the push. The ref did not exist on
the server. The push was accepted only after the commit was amended to drop
the file.

The CI scan and the scheduled sweep come later. The CI scan sees the commits
that a pipeline builds. The sweep reads history, including commits that passed
before a hook existed, so it is the check for old exposure. Both are covered
in the sweep section below.

The build layer matters because a value passed as a build argument is written
into the image. Docker's secrets page says "Build arguments and environment
variables are inappropriate for passing secrets" because they persist in the
image ([Docker build
secrets](https://docs.docker.com/build/building/secrets/)). A secret mount,
`RUN --mount=type=secret`, keeps the value out of the layers. In the recorded
run the image built with a build argument had 2 history lines holding the
token, and the image built with a secret mount had 0.

The last layer is the running workload. Kubernetes says that "anyone who is
authorized to create a Pod in a namespace can use that access to read any
Secret in that namespace"
([Secrets](https://kubernetes.io/docs/concepts/configuration/secret/)). So the
Pod layer is also an access layer. A value written into a Pod manifest is
visible to anyone who can read that Pod. In the recorded run `kubectl describe
pod` printed the literal value from the manifest, while a Pod that used
`secretKeyRef` printed a placeholder. A value can also leak through a log
line. The lab's scan of kubectl output found findings in the leaky describe
output, in `get -o yaml` and in the pod log, and none in the safe run.

### A leak response, in order (Mermaid)

```mermaid
flowchart TD
  A["1. Is it still live?"] --> B["2. Blast radius:<br/>what can it read or do?"]
  B --> C["3. Revoke at the provider"]
  C --> D["4. Check the provider audit log<br/>for use while it was live"]
  D --> E["5. Rotate every secret<br/>the credential could read"]
  E --> F["6. Decide on a history rewrite<br/>(last, and often unnecessary)"]
  F --> G["7. Record what happened and why"]
```

The order matters because each step depends on the one before it. The blast
radius depends on whether the credential still works. The audit log tells you
whether the leak was an incident or a hygiene fix. A rewrite is worth
considering only after everything that could use the value has been cut off,
and it comes last because it changes nothing about the copies that already
exist. GitHub says as much: removing a secret from history "is time-intensive
and often unnecessary if you've already revoked the credential" (see
[About secret scanning][scanning]).

Check, do not assume, at every step. A value that was already revoked needs
no revocation, but it still needs the rest of the list, because it can have
been used before it was revoked. Part 7 of the lab walks the list on a real
ServiceAccount token, with the evidence for each step. The provider
audit-log lookup is cited and not run, because it needs a cloud account. Push
protection, covered above, is cited and not run too, because it needs a GitHub
repository with Secret Protection.

## Push protection, secret scanning alerts and the bypass flow

Push protection stops a secret before it reaches the repository. It checks the
push on the command line, in the web UI, in file uploads and in REST API
requests ([about push protection][push-protection-docs]). Secret scanning is a
different feature. It looks at what is already stored, and it records what it
finds as alerts.

Availability depends on the repository. Push protection for repositories
"requires GitHub Secret Protection to be enabled" and is off by default. Push
protection for users is on by default on GitHub.com for public repositories.
Check the settings of the repository you are protecting, not only your own
account.

When a push is blocked, the person pushing can bypass it by giving a reason.
By default anyone with write access can do that. The reasons behave
differently:

- "It's used in tests" closes the alert as used in tests.
- "It's a false positive" closes the alert as a false positive.
- "I'll fix it later" leaves the alert open.

The third reason matters most. An open alert is a standing task, not a closed
record, so it should be the one you watch.

Each bypass raises an alert in the repository's Security tab, adds an
audit-log event, and emails the owners, security managers and repository
administrators who are watching the repository. Delegated bypass has two parts. Bypass privileges let a user
bypass and approve other contributors' requests. An exemption lets a user push
without triggering push protection. Give both to as few people as you can, and
read every bypass email that arrives. Make sure the owners watch the
repository, or the email does not reach them.

From the command line, a blocked push prints `remote:` lines. They name the
secret type, the commit and the path, and they include a URL. To bypass, open
that URL as the user who pushed, choose a reason, click "Allow me to push this
secret", and push again within three hours ([push protection from the command
line][push-protection-from-the-command]). The bypass does not remove the
secret. A bypass without a removal leaves the value in the history and in
every clone that has it. To remove a secret from the latest commit, delete it
from the file, amend the commit and push again. For an earlier commit, use an
interactive rebase to stop at that commit, then amend it.

Secret scanning scans the full Git history on all branches. It also covers
issues, pull requests, discussions, wikis and secret gists. It runs at no cost
on public repositories. For organization-owned private and internal
repositories it requires GitHub Secret Protection ([about secret
scanning][scanning]).

When a partner's secret is detected, GitHub notifies the provider so the
provider can act, for example by revoking the credential. Those partner alerts
are not shown in your repository's alerts. Validity checks are optional. They
show whether a detected secret is still active, and they may contact the
issuing service.

When you close an alert, pick a reason from the "Close as" menu. For a leaked
secret GitHub advises rotating it first, because disclosing it can get it
revoked. For a personal access token, GitHub advises deleting the token and
creating a new one ([resolving alerts][resolving-alerts]).

Why this guide cannot run push protection: the feature needs a GitHub
repository with GitHub Secret Protection enabled, or a public repository, and
it needs a real secret pattern to trigger. This guide does not push a
secret-shaped string to a repository it does not control. The lab's
pre-receive hook is a stand-in for the server-side check. It is not push
protection. It is a Git hook on the lab's own server, so it has no bypass
reasons, no GitHub alert and no audit-log event. Read the recorded run as
proof of the mechanism, not of GitHub's feature.

## Baselines for a legacy repository

A legacy repository already holds secrets. If you block every finding on the
day you add a scanner, nobody can push, and the scanner gets turned off. A
baseline records the findings you already know about, so the scan fails only
on new ones.

### gitleaks

`--baseline-path` takes any earlier gitleaks report. The gitleaks README says
that "report output (findings.json) will only contain new issues" ([gitleaks
README](https://github.com/gitleaks/gitleaks/blob/v8.30.1/README.md)). You
can therefore build the baseline from a report you already have, and
`--redact` keeps the secret values out of the file you commit. In the
recorded run the baseline held one finding. With `--baseline-path` the same
scan exited 0. A new commit with a new token made that scan fail, with
exit 1. The README also describes a `.gitleaksignore` file of finding
fingerprints, which is the other way to accept one finding at a time.

Tools differ in what they report. In the recorded run gitleaks' default rules
reported the GitHub token in the legacy repository and not its `DB_PASSWORD`
line, and detect-secrets reported both. A config file with
`[extend] useDefault = true` adds your own rules to the built-in set, as the
lab does in Part 5.

### detect-secrets

detect-secrets builds its baseline from a scan of the files. Its README writes
the scan to `.secrets.baseline`. The `detect-secrets-hook` command, given the
baseline with `--baseline`, blocks any secret that is not already in that
file. The `audit` command labels the recorded results one by one
([detect-secrets
README](https://github.com/Yelp/detect-secrets/blob/v1.5.0/README.md)). In the
recorded run the scan found two results in one file, a GitHub token and a
secret keyword, using 27 plugins. The hook passed on every tracked file with
the baseline. A staged new file failed with exit 1. A line marked
`# pragma: allowlist secret` passed.

The same README says its approach "avoids the overhead of digging through all
git history". The tool does not read history. A hook that passes says nothing
about commits already in the repository, so pair it with a history scan, the
sweep below.

### A baseline is a debt list, not an allowlist

A baseline records findings. It does not accept them. Give each entry an
owner, a reason and an expiry date, and write the reason where a reviewer
will read it: in the pull request that adds the entry, or in the triage
record. Chapter 05.09 records a reason and an expiry date for every exception
in its registry, and its section on [exceptions with an expiry
date](../05-security/09-running-security-on-a-platform-team.md) is the habit
to copy. An entry with no expiry is a permanent exception that nobody
reviews, and a baseline full of those has become an allowlist. When the date
passes, the finding goes back into the queue. Who may approve an entry is the
subject of chapter
[18.02](02-devsecops-lifecycle-and-operating-model.md).

## The sweep and the history

A clean working tree proves nothing about the history. A scan of today's files
says the current files are clean. It does not say the repository never held a
secret. Chapter [07.03](../07-delivery/03-cicd-pipeline.md) shows this with
`make-history.sh`, and its `secrets` stage runs `gitleaks-history` and
`trufflehog-history` for it. This chapter adds the schedule: a sweep that
reads every commit on every branch, on a timer, and keeps the report.

gitleaks has three scan modes, `git`, `dir` and `stdin`. A `dir` scan reads
the files as they are now. A `git` scan reads the commits. In the recorded
run, on the repository that the lab builds with its history script,
`gitleaks dir` found nothing and exited 0. `gitleaks git` wrote a SARIF
report with one result, a GitHub token in `.env`, and exited 1. A sweep that
uses only `dir` misses that case.

Some options matter for the sweep. `--log-opts` passes options to `git log
-p`, so you can limit the commits a scan reads. `--max-archive-depth` defaults
to 0, which means archives are not opened unless you raise it, so a secret
inside a tarball in the history is missed by default. `--redact` takes a
percentage and defaults to 100, so the report does not print the value. Keep
it that way. A report that prints secrets becomes one more place to clean up.

GitHub's own secret scanning covers the full history on all branches, as
described above. A sweep you run covers what your tool is pointed at. Treat it
as a second check, not a replacement. Any finding from either one is a leak,
so it starts the leak response at the top of the order above.

The history is the last place to act. GitHub's removal guide says that for a
password, token or credential you first revoke or rotate it, and that it
recommends rewriting history only for data that cannot be revoked or rotated
([removing sensitive data][removal]). Part 7 of the lab shows the two rewrites
and what they leave behind.

## Hands-on: from a commit to a rotated secret

**Run it with its script.** The blocks below show what
[labs/18-10.sh](../examples/security-lab/labs/18-10.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-10.sh`.
It needs Linux on x86-64, and its cluster parts need a `kind-` context.

The lab is one script, `labs/18-10.sh`, in ten parts. Parts 1 to 5 are the
developer side: scanners, hooks, a sweep and a build. Parts 6 to 10 are the
response: a leaked token, where values leak, a rotation and an inventory. This
chapter quotes the recorded run step by step. The step numbers are the
transcript's, and each output block is a run of consecutive lines from it.
Every credential in the lab is a fake that the script builds as it runs, so no
value in this chapter belongs to anyone.

### Lab header

- **Tier.** Tier A, on kind. Parts 1 to 5 need no cluster. Parts 6 to 10 run
  on a kind cluster you own: kind v0.33.0, one node on Kubernetes v1.37.0,
  kubectl v1.37.2, Helm v3.22.1 and containerd 2.3.4. The script refuses the
  cluster half unless the kubectl context starts with `kind-`. Run it only
  against clusters and repositories you own.
- **Recorded run.** [Run 6 on GitHub Actions][run-6-on-github-actions], a
  rerun after steps 2 and 3 were changed to unpack and run gitleaks and
  actionlint only once their check has passed. Runs 1 to 5 recorded the script
  before that change. The "Run the lab" step took 1 minute 49 seconds. The
  runner was Ubuntu 26.04.1 LTS with 4 vCPU, about 16
  GiB, Docker 29.4.2, git 2.56.1, jq 1.8.1 and Python 3.14.4. Every in-script
  check passed (`checks failed: 0`). Lines that start `check ok` are the
  script's own assertions on what it just did.
- **Script and transcript.** The script is
  [labs/18-10.sh](../examples/security-lab/labs/18-10.sh) and the transcript is
  [evidence/18-10.txt](../examples/security-lab/evidence/18-10.txt). The script
  runs only on Linux on x86-64, because it pins the digest of each tool for
  that platform.
- **Tools.** gitleaks 8.30.1, actionlint 1.7.12 and the Reloader chart 2.2.21
  are downloaded and checked against a published SHA-256 before they run.
  detect-secrets 1.5.0 and git-filter-repo 2.47.0 come from PyPI in pip's
  hash-checking mode, with their dependencies. Busybox and Reloader images are
  pinned by digest.
- **What it creates, and cleanup.** Three namespaces, `p18-10-leak`,
  `p18-10-app` and `p18-10-reloader`, one Helm release and two local images,
  `p18-10/bad:lab` and `p18-10/good:lab`. The script deletes all of them
  (step 50). A kind node is a container, and nothing reaches a cloud account.
  The Git "server" is a bare repository in a temporary directory, so nothing
  is pushed to a real remote. The one real credential is a ServiceAccount
  token of the lab cluster, which the lab deletes.
- **Timings vary.** A file-mounted Secret reached its Pod after 70, 75, 75,
  55, 70 and 55 seconds in the six runs, and Reloader rolled a Deployment
  after 3, 3, 33, 3 and 3 seconds (runs 2 to 6). The chapter gives the figure
  of the run it quotes and no fixed number.

**What did not work the first time.** These were fixed in the script before
run 5.

- `detect-secrets-hook` run through `xargs` reported exit 123, not 1, because
  `xargs` wraps the failure of a child. The script now passes the file names
  directly.
- The first "fix the commit" step ran `git commit --amend` on a commit that
  held only the secret file, and git refused it as empty. The lab commit now
  adds `app.conf` as well.
- After `kubectl rollout restart` the check read the log of the Pod that was
  still terminating (`Found 2 pods, using pod/...`) and saw the old value. The
  script now reads the newest Pod.
- The first run looked for `--mount=type=secret` in `docker history` and found
  nothing. BuildKit records the command, not the mount flag (step 23).
- The script printed the pre-receive hook before it existed
  (`cat: ...: No such file or directory`, run 3).
- The count of Reloader ClusterRoles ran before the install, so it said 0 for
  the wrong reason (run 4). It now runs after the install.
- A local check before the first run found that gitleaks cannot write its
  report to `/dev/stdout` ("permission denied"), and that
  `git filter-repo --sensitive-data-removal` keeps the `origin` remote, so a
  later `git remote add origin` fails. Both are fixed in the script.
- BFG Repo-Cleaner was dropped. Its 1.15.0 release publishes no SHA-256 to
  check a download against (see Cited, not run).

### Part 1: the tools, pinned and verified

Each tool is downloaded, checked against its published SHA-256, and only then
run. That proves integrity, not authenticity. A digest from the same release
page shows the file is the one published there, not that the publisher is who
you expect. The pins sit in the repository so review can see them.

Step 1 records the versions the runner already has.

```bash
git --version
jq --version
python3 --version
docker version --format 'docker server {{.Server.Version}}'
```

<!-- gate: output -->
```text
git version 2.56.1
jq-1.8.1
Python 3.14.4
docker server 29.4.2
```

Step 2 fetches gitleaks from its
[v8.30.1 release](https://github.com/gitleaks/gitleaks/releases/tag/v8.30.1).
`sha256sum -c` fails the step if the tarball does not match, and the `&&` at
the end of each line means nothing after it runs: the tarball is not unpacked
and gitleaks does not start.

```bash
curl -sSfL -o "gitleaks_8.30.1_linux_x64.tar.gz" "https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz"
echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb  gitleaks_8.30.1_linux_x64.tar.gz" | sha256sum -c &&
tar -xzf "gitleaks_8.30.1_linux_x64.tar.gz" -C bin gitleaks &&
gitleaks version
```

<!-- gate: output -->
```text
gitleaks_8.30.1_linux_x64.tar.gz: OK
8.30.1
```

Step 3 does the same for actionlint, from its
[v1.7.12 release](https://github.com/rhysd/actionlint/releases/tag/v1.7.12).

```bash
curl -sSfL -o "actionlint_1.7.12_linux_amd64.tar.gz" "https://github.com/rhysd/actionlint/releases/download/v1.7.12/actionlint_1.7.12_linux_amd64.tar.gz"
echo "8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8  actionlint_1.7.12_linux_amd64.tar.gz" | sha256sum -c &&
tar -xzf "actionlint_1.7.12_linux_amd64.tar.gz" -C bin actionlint &&
actionlint -version | head -1
```

<!-- gate: output -->
```text
actionlint_1.7.12_linux_amd64.tar.gz: OK
1.7.12
```

Step 4 installs the two Python tools in a virtual environment. With
`--require-hashes`, pip refuses any wheel whose hash is not in
`requirements.txt`. The wheel digests are listed on PyPI for
[detect-secrets 1.5.0](https://pypi.org/pypi/detect-secrets/1.5.0/json) and
for [git-filter-repo 2.47.0](https://pypi.org/pypi/git-filter-repo/2.47.0/json).

```bash
python3 -m venv venv && venv/bin/pip install --quiet --require-hashes --no-deps -r requirements.txt && echo "pip exit=0"
detect-secrets --version
git filter-repo --version
```

The script puts the virtual environment's `bin` directory on `PATH`, so
the last two commands find the tools.

<!-- gate: output -->
```text
pip exit=0
1.5.0
a40bce548d2c
```

`git filter-repo --version` prints a 12-character hash, not 2.47.0. The pin
is enforced by the hashes in `requirements.txt`, not by this output.

### Part 2: a legacy repository, adopted without a red build

A scanner turned on across a repository with old findings either fails every
commit or gets switched off. A baseline records today's findings, so the
scanner fails only on new ones.

The legacy repository is made by the script. One commit holds a token-shaped
string and a password. `fake_pat` builds the token at run time, `ghp_` and 36
characters, so no file of the guide holds one. The password is the same fake
in every run.

```bash
fake_pat() { printf 'ghp_%s' "$(printf "$1%.0s" 1 2 3 4 5 6 7 8 9 | cut -c1-36)"; }
make_legacy() {
  rm -rf "$1" && mkdir -p "$1" && git -C "$1" init -q
  printf 'GITHUB_TOKEN = "%s"\nDB_PASSWORD = "correct-horse-battery-staple"\n' "$(fake_pat NOTAREALTOKEN)" >"$1/settings.py"
  echo "A service that was written before anyone scanned it." >"$1/README"
  git -C "$1" add -A && git -C "$1" commit -q -m "the legacy service, credentials and all"
}
```

Step 5 runs the scan on the working tree. `glsum` is the wrapper from step 13.
It runs gitleaks with redacted output and prints one line per finding. The
first run is red.

```bash
(cd legacy && glsum dir .; echo "exit=$?")
```

<!-- gate: output -->
```text
  github-pat settings.py:1
exit=1
```

Step 6 writes the baseline and commits it. `--redact` keeps the secret values
out of a file that goes into git. `--exit-code 0` records the findings without
failing the step.

```bash
(cd legacy && gitleaks git . --no-banner --no-color --log-level error --redact --report-format json --report-path .gitleaks-baseline.json --exit-code 0; jq -r 'length | "findings in the baseline: \(.)"' .gitleaks-baseline.json; grep -c REDACTED .gitleaks-baseline.json | sed 's/^/REDACTED markers in the file: /'; git add .gitleaks-baseline.json && git commit -q -m "adopt gitleaks: baseline of the existing findings" && git log --format=%s -1)
```

<!-- gate: output -->
```text
findings in the baseline: 1
REDACTED markers in the file: 2
adopt gitleaks: baseline of the existing findings
```

Step 7 runs the scan against that baseline. Only new issues are reported, so
the old finding no longer fails the step.

```bash
(cd legacy && glsum git . --baseline-path .gitleaks-baseline.json; echo "exit=$?")
```

<!-- gate: output -->
```text
exit=0
```

**Deliberate.** Step 8 adds a new token in a new commit, and only that
finding fails.

```bash
(cd legacy && printf 'STRIPE_STYLE = "%s"\n' "$(fake_pat BRANDNEWTOKEN)" > payments.py && git add payments.py && git commit -q -m "add payments" && glsum git . --baseline-path .gitleaks-baseline.json; echo "exit=$?")
```

<!-- gate: output -->
```text
  github-pat payments.py:1
exit=1
```

Steps 9 to 12 do the same with detect-secrets, which stores a hash of each
secret in its baseline, not the value. Step 9 builds the baseline and prints
its shape.

```bash
(cd legacy-ds && detect-secrets scan > .secrets.baseline; jq -c '{version: .version, plugins: (.plugins_used | length), files: (.results | keys), types: [.results[][] | .type]}' .secrets.baseline; jq -r '.results[][] | keys | join(",")' .secrets.baseline | sort -u | sed 's/^/fields of one result: /')
```

<!-- gate: output -->
```text
{"version":"1.5.0","plugins":27,"files":["settings.py"],"types":["GitHub Token","Secret Keyword"]}
fields of one result: filename,hashed_secret,is_verified,line_number,type
```

detect-secrets reports two results in `settings.py`, where gitleaks reported
one. Step 10 commits the baseline and runs the hook on every tracked file.

```bash
(cd legacy-ds && git add .secrets.baseline && git commit -q -m "adopt detect-secrets: baseline" && detect-secrets-hook --baseline .secrets.baseline $(git ls-files); echo "exit=$?")
```

<!-- gate: output -->
```text
exit=0
```

**Deliberate.** Step 11 stages a file with a new secret and runs the hook on
that file.

```bash
(cd legacy-ds && printf 'API_SECRET = "%s"\n' "$(fake_pat ANOTHERFAKETOKEN)" > new_client.py && git add new_client.py && detect-secrets-hook --baseline .secrets.baseline $(git diff --staged --name-only); echo "exit=$?")
```

<!-- gate: output -->
```text
ERROR: Potential secrets about to be committed to git repo!

Secret Type: Secret Keyword
Location:    new_client.py:1

Secret Type: GitHub Token
Location:    new_client.py:1

Possible mitigations:
  - For information about putting your secrets in a safer place, please ask in
    #security
  - Mark false positives with an inline `pragma: allowlist secret` comment

If a secret has already been committed, visit
https://help.github.com/articles/removing-sensitive-data-from-a-repository
exit=1
```

Step 12 allowlists one line that matches but is not a secret.

```bash
(cd legacy-ds && printf 'EXAMPLE_PASSWORD = "not-a-real-password-just-docs"  # pragma: allowlist secret\n' > docs_example.py && detect-secrets-hook docs_example.py; echo "exit=$?")
```

<!-- gate: output -->
```text
exit=0
```

Use the comment only for a line you have read and judged. It shows in review.

The three ways to accept a finding, and when to pick each:

| Mechanism | What it records | What it scans | Pick it when |
|---|---|---|---|
| gitleaks baseline | An earlier report, passed with `--baseline-path` | Files, or every commit in `git` mode | The repository uses gitleaks for the hook and the sweep |
| detect-secrets baseline | `.secrets.baseline`: type, file, line and a hash of each secret | The files you pass it, not history | A hook on staged files must fail only on new secrets |
| Inline allowlist | A `# pragma: allowlist secret` comment | That one line | You have read the line and judged it is no secret |

Both tools do the same job, so pick one per repository and say why. gitleaks
is the default here: it reads history, so it drives the hook and the sweep
(Parts 3 and 4). detect-secrets is shown because its hook takes a baseline and
fails only on secrets not in it, and its README says it does not read
history, so it cannot be the sweep. With gitleaks the other way to accept one
finding is a fingerprint in `.gitleaksignore`.

### Part 3: a hook that can be skipped, and a server that cannot

The client-side hook runs before a commit exists, and a client can skip it. The
server-side hook runs when the push arrives, whatever the client did.

Step 13 prints the scan wrapper and both hooks before you run anything.

```bash
cat bin/glsum layers/app/.git/hooks/pre-commit layers/origin.git/hooks/pre-receive
```

<!-- gate: output -->
```text
#!/bin/sh
rep=$(mktemp)
gitleaks "$@" --no-banner --no-color --log-level error --redact --report-format json --report-path "$rep"
rc=$?
jq -r '.[]? | "  \(.RuleID) \(.File):\(.StartLine)"' "$rep" 2>/dev/null
rm -f "$rep"
exit $rc
#!/bin/sh
echo "pre-commit: scanning the staged changes"
exec glsum git --pre-commit --staged .
#!/bin/sh
zero=0000000000000000000000000000000000000000
while read old new ref; do
  [ "$new" = "$zero" ] && continue
  if [ "$old" = "$zero" ]; then range="$new --not --all"; else range="$old..$new"; fi
  if ! glsum git . --log-opts="$range"; then
    echo "pre-receive: refused $ref, a secret is in the pushed commits" >&2
    exit 1
  fi
done
```

The script installs the second script as `.git/hooks/pre-commit` in the
working clone and the third as `hooks/pre-receive` of a bare repository,
`origin.git`, that stands in for the server. Both are executable shell
scripts.

`pre-receive` reads one line per ref, `<old-oid> SP <new-oid> SP <ref-name>`,
from
[githooks](https://git-scm.com/docs/githooks). A new ref has the all-zero old
name, which the script checks for. A non-zero exit refuses every ref in the
push.

Step 14 stages a config file and a file with a token, then commits.

```bash
(cd layers/app && printf 'port=8080\n' > app.conf && printf 'TOKEN=%s\n' "$(fake_pat HOOKDEMOTOKEN)" > leak.env && git add app.conf leak.env && git commit -m "add config"; echo "exit=$?")
```

<!-- gate: output -->
```text
pre-commit: scanning the staged changes
  github-pat leak.env:1
exit=1
```

**Deliberate.** Step 15 runs `git commit --no-verify`, which skips the
`pre-commit` hook, as [git-commit](https://git-scm.com/docs/git-commit)
documents, and the commit lands.

```bash
(cd layers/app && git commit --no-verify -q -m "add config" && git log --format='%h %s' -1)
```

<!-- gate: output -->
```text
9bd6669 add config
```

**Deliberate.** Step 16 pushes the commit with the token, and the server
refuses it.

```bash
(cd layers/app && git push origin main 2>&1 | scrub | sed 's/^remote: //; s/ *$//' | grep -v '^$'; echo "pushed? $(git -C "$work/layers/origin.git" rev-parse --verify -q refs/heads/main >/dev/null && echo yes || echo no)")
```

<!-- gate: output -->
```text
  github-pat leak.env:1
pre-receive: refused refs/heads/main, a secret is in the pushed commits
To layers/origin.git
 ! [remote rejected] main -> main (pre-receive hook declined)
error: failed to push some refs to 'layers/origin.git'
pushed? no
```

`pushed? no` is the check that matters. The ref was never created on the
server.

`scrub` is a helper in the script that removes the temporary directory's path
from a line, so the transcript shows relative names.

This pre-receive hook is a local stand-in for GitHub push protection, not the
real thing. It refuses the push before the ref moves, which is the same
mechanism. It has none of GitHub's partner patterns, no bypass reasons and no
alerts.

Step 17 fixes it. The file leaves the commit, the commit is amended, and the
push is repeated.

```bash
(cd layers/app && git rm -q --cached leak.env && rm leak.env && git commit -q --amend -m "add config, without the token" && git push origin main 2>&1 | scrub | sed 's/^remote: //; s/ *$//' | grep -v '^$'; echo "pushed? $(git -C "$work/layers/origin.git" rev-parse --verify -q refs/heads/main >/dev/null && echo yes || echo no)")
```

<!-- gate: output -->
```text
pre-commit: scanning the staged changes
To layers/origin.git
 * [new branch]      main -> main
pushed? yes
```

The push is accepted. The commit that held the token was never pushed, but it
stays in this clone's object store until garbage collection.

### Part 4: a scheduled sweep

The hooks see only what is being committed or pushed now. A sweep reads every
commit on every branch, on a timer. detect-secrets [avoids digging through all
git history][detect-secrets-readme], so the sweep uses gitleaks in `git` mode.

Step 18 prints the workflow and checks it with actionlint. It runs at 03:17 UTC
on Mondays and can be started by hand.

```bash
cat sweep/.github/workflows/secret-sweep.yml
(cd sweep && actionlint -color=false .github/workflows/secret-sweep.yml; echo "exit=$?")
```

<!-- gate: output -->
```text
name: secret sweep
on:
  schedule:
    - cron: "17 3 * * 1"
  workflow_dispatch:
permissions: {}
jobs:
  sweep:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Install gitleaks at a pinned release
        env:
          GITLEAKS_SHA256: 551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
        run: |
          set -euo pipefail
          f=gitleaks_8.30.1_linux_x64.tar.gz
          curl -sSfL -o "$f" "https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/$f"
          echo "${GITLEAKS_SHA256}  $f" | sha256sum -c
          tar -xzf "$f" gitleaks
      - name: Scan every commit on every branch
        run: ./gitleaks git . --redact --report-format sarif --report-path gitleaks-sweep.sarif
      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        if: always()
        with:
          name: gitleaks-sweep
          path: gitleaks-sweep.sarif
          retention-days: 30
exit=0
```

The controls matter more than the steps. `permissions: {}` gives the workflow
no token rights, and the job asks only for `contents: read`.
`fetch-depth: 0` gives the scan the whole history.
`persist-credentials: false` keeps the checkout credential out of `.git`. The
gitleaks tarball is checked against its SHA-256 before it is unpacked, and
each action is pinned to a commit.

Step 19 builds the repository that the 07.03 secrets stage builds. Its files on
disk are clean, and its history holds a token. The fixture is
[make-history.sh](../examples/bookstore/ci/fixtures/make-history.sh).

```bash
bash "$REPO/full-guide/examples/bookstore/ci/fixtures/make-history.sh" "$work/sweep/history-target"
(cd sweep/history-target && echo "files on disk:" && glsum dir .; echo "exit=$?")
```

<!-- gate: output -->
```text
files on disk:
exit=0
```

Step 20 runs the sweep as the job does: every commit, redacted output, SARIF
written to a file.

```bash
(cd sweep/history-target && gitleaks git . --no-banner --no-color --log-level error --redact --report-format sarif --report-path "$work/gitleaks-sweep.sarif"; echo "exit=$?"; jq -r '.runs[0].results | "SARIF results: \(length)", (.[] | "  \(.ruleId) \(.locations[0].physicalLocation.artifactLocation.uri)")' "$work/gitleaks-sweep.sarif")
```

<!-- gate: output -->
```text
exit=1
SARIF results: 1
  github-pat .env
```

The exit 1 means the token was found in history, not on disk. The upload step
runs with `if: always()`, so the report is kept even when the scan fails.

Chapter [07.03](../07-delivery/03-cicd-pipeline.md) runs the same scan as
`gitleaks-history`, next to TruffleHog's history mode, in its `secrets` stage.
What this part adds is the schedule, the SARIF report kept as an artifact for
30 days, and the need for someone to triage it. A sweep nobody reads is the
production note on owners below.

### Part 5: a build secret that stays out of the image

A build argument is passed with `--build-arg`. Docker keeps it in the image
history, so anyone who can pull the image can read it. A build secret is
mounted into one `RUN` step and does not end up in a layer. The Docker page on
build secrets says: "Build arguments and environment variables are
inappropriate for passing secrets." See
[Docker build secrets](https://docs.docker.com/build/building/secrets/).

By default the mount appears at `/run/secrets/<id>`. The `target=` option
changes that path, and `env=` exposes the value as an environment variable.
This part uses neither.

The scanner here is gitleaks v8.30.1. Its
[README](https://github.com/gitleaks/gitleaks/blob/v8.30.1/README.md) describes
the config file. The lab's rule file keeps the built-in rules on with
`[extend] useDefault = true`, and adds one rule for the lab's own credential
shape. Step 21 prints the rule file and both Dockerfiles:

```bash
cat demo.toml build/Dockerfile.bad build/Dockerfile.good
```

<!-- gate: output -->
```text
title = "lab rules"

[extend]
useDefault = true

[[rules]]
id = "lab-demo-secret"
description = "The lab's own credential shape"
regex = '''demo-secret-[a-z0-9]{16}'''
keywords = ["demo-secret-"]
FROM busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4
ARG API_TOKEN
RUN echo "token has ${#API_TOKEN} characters" > /etc/build-note
FROM busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4
RUN --mount=type=secret,id=api_token \
    echo "token has $(wc -c < /run/secrets/api_token) bytes" > /etc/build-note
```

`Dockerfile.bad` takes the token as `ARG API_TOKEN`, so the value is a build
argument. `Dockerfile.good` mounts the same token with
`RUN --mount=type=secret,id=api_token` and reads it from
`/run/secrets/api_token` during the step. The base image is pinned by digest,
which is the digest that busybox `1.38` resolves to on Docker Hub (checked on
2026-12-11).

The token in `build/token.txt` is a value of the lab's own shape, `demo-secret-`
and 16 characters, built at run time by `fake_lab`. `mask` is a `sed` that
hides such a value, so the transcript never holds one.

```bash
fake_lab() { printf 'demo-secret-%s' "$(printf "$1%.0s" 1 2 3 4 5 6 7 8 | cut -c1-16)"; }
mask() { sed -E 's/demo-secret-[a-z0-9]{16}/demo-secret-<16 characters>/g'; }
printf '%s' "$(fake_lab q7x2)" > token.txt
```

Step 21 then builds both images. The bad one gets the token as a build
argument. The good one gets it from a file, through `--secret`:

```bash
(cd build && docker build -q -f Dockerfile.bad --build-arg API_TOKEN="$(cat token.txt)" -t p18-10/bad:lab . >/dev/null && echo "bad image built")
(cd build && docker build -q -f Dockerfile.good --secret id=api_token,src=token.txt -t p18-10/good:lab . >/dev/null && echo "good image built")
```

<!-- gate: output -->
```text
bad image built
good image built
```

Step 22 counts the history lines of each image that contain the token. The
value is the one in `build/token.txt`, and it is 28 bytes long:

```bash
for img in bad good; do printf '%s: ' "$img"; docker history --no-trunc --format '{{.CreatedBy}}' "p18-10/$img:lab" | grep -c -F -- "$(cat build/token.txt)"; done
```

<!-- gate: output -->
```text
bad: 2
good: 0
```

The bad image has two history lines with the value in them. The good image has
none. Step 23 shows those lines with the value hidden, through the `mask`
helper above. `mask` is not a standard command. Run the same pipeline without
it and your own terminal prints the real value.

```bash
docker history --no-trunc --format '{{.CreatedBy}}' p18-10/bad:lab | grep -F -- "$(cat build/token.txt)" | mask | cut -c1-120
docker history --no-trunc --format '{{.CreatedBy}}' p18-10/good:lab | grep api_token | cut -c1-160
```

<!-- gate: output -->
```text
RUN |1 API_TOKEN=demo-secret-<16 characters> /bin/sh -c echo "token has ${#API_TOKEN} characters" > /etc/build-note # bu
ARG API_TOKEN=demo-secret-<16 characters>
RUN /bin/sh -c echo "token has $(wc -c < /run/secrets/api_token) bytes" > /etc/build-note # buildkit
```

The first two lines are the bad image: the `RUN |1 API_TOKEN=...` line and the
`ARG` line. The third is the good image's `RUN` line. It has no value in it.
`docker history` does not record the `--mount` flag, so the line still shows the
command, with `/run/secrets/api_token` in place of the value. The proof is the
absence of the value, not the presence of the flag.

Step 24 is the whole image. The script unpacks every layer of each image into
a directory. `unpack` saves the image and extracts the layer archives inside
it:

```bash
unpack() {
  docker save "$1" -o "$2.tar" && mkdir -p "$2" && tar -xf "$2.tar" -C "$2" 2>/dev/null
  find "$2" -type f -size +0 | while read -r f; do mkdir "$f.d" && tar -xf "$f" -C "$f.d" 2>/dev/null; done
}
unpack p18-10/bad:lab bad-x
unpack p18-10/good:lab good-x
```

Then `grep` searches those files for the token, and the lab rule runs on the
same files through gitleaks in `dir` mode. `glsum` is the lab's wrapper around
that scan:

```bash
for img in bad good; do printf '%s: grep finds the token in %s file(s); gitleaks with the lab rule reports %s\n' "$img" "$(grep -rlF -- "$(cat build/token.txt)" "$img-x" 2>/dev/null | wc -l | tr -d ' ')" "$(glsum dir "$img-x" --config demo.toml | grep -c lab-demo-secret)"; done
```

<!-- gate: output -->
```text
bad: grep finds the token in 1 file(s); gitleaks with the lab rule reports 2
good: grep finds the token in 0 file(s); gitleaks with the lab rule reports 0
```

In the bad image the token sits in one file, and the lab rule reports two
findings on that image. The good image has none in any layer. The two findings
match the two history lines of step 22, so the one file is probably the image
configuration. That is an inference: the transcript does not name the file.

Step 25 checks the good image at run time. It runs as UID 65532, with a
read-only root filesystem, all capabilities dropped and no new privileges. The
secret is not there, and the build note records only the length:

```bash
docker run --rm --user 65532 --read-only --cap-drop ALL --security-opt no-new-privileges "p18-10/good:lab" sh -c 'ls /run/secrets 2>&1; cat /etc/build-note'
```

<!-- gate: output -->
```text
ls: /run/secrets: No such file or directory
token has 28 bytes
```

The mount keeps the value out of every layer and out of the running container.
For why a build argument lands in the history, and for the planted-secret
control this lab reuses, see
[Part 00 ch.02](../00-foundations/02-containers-and-images.md). This part adds
the secure form.

A secret mount is readable by the `RUN` command that has it, so a command that
writes the value into a file in the image defeats the mount. The lab did not
run that case. It is reasoning from how the mount works, not evidence, which is
why step 24 scans every layer instead of trusting the Dockerfile. The `env=`
form of `--secret` and SSH mounts are in Docker's documentation and were not
run (see Cited, not run).

### Part 6: the cluster half, restricted from the start

The cluster half runs only against a kind cluster you own. Step 26 checks that
no `p18-10` namespace from an earlier run is left, and the check prints
`none left`.

Step 27 creates three namespaces, each labelled `restricted` for enforce,
audit and warn at Kubernetes v1.37, and a default-deny NetworkPolicy in two of
them. The file is `namespaces.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-10-leak
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-10-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-10-reloader
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-10-leak
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-10-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

The `enforce` label tells the API to refuse any pod in the namespace that
does not meet the `restricted` level, so every pod in it has to carry the
baseline. The policy with `podSelector: {}` selects every pod in its
namespace. It lists both policy types and no rules, so it allows no traffic
until another policy allows some. The levels and what `restricted` checks are in
[Part 05 ch.02](../05-security/02-pod-security.md).

```bash
kubectl apply -f namespaces.yaml
NS="p18-10-leak p18-10-app p18-10-reloader"
kubectl get ns $NS -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
namespace/p18-10-leak created
namespace/p18-10-app created
namespace/p18-10-reloader created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/default-deny created
NAME              STATUS   AGE   ENFORCE
p18-10-leak       Active   0s    restricted
p18-10-app        Active   0s    restricted
p18-10-reloader   Active   0s    restricted
```

The `kubectl get` command runs once. `$NS` holds the three names, and the table
has one row for each. Because the labels are in place before
any workload arrives, a pod that breaks the baseline fails at admission rather
than running.

### Part 7: a leak response, in order

A credential that reaches a repository is leaked the moment someone else can
read it. This part answers one leak, in the namespace `p18-10-leak`, in the
order of the second diagram. The leaked credential is a legacy
`kubernetes.io/service-account-token` Secret, `deploy-bot-token`. It is a
real, long-lived credential that the lab can create, use, revoke and check,
and a cloud access key would follow the same pattern. Kubernetes calls this
form legacy and recommends the short-lived, rotating TokenRequest token
instead. A token held in a Secret stays valid until someone revokes it, so its
exposure lasts that long. The [Secret documentation][k8s-sa-token-secrets]
explains the difference.

Two workloads read a second Secret, `payments-api-key`. `checkout` reads it as
an environment variable, and `reporter` reads it from a file on a volume. That
split decides the rotation stage, so keep it in mind. Each workload logs a
fingerprint of the value it reads, never the value.

Step 28 creates `payments-api-key` and applies `leak-workloads.yaml`. `KEY1`
is a fixed throwaway string that the script sets. The ServiceAccount
`deploy-bot` is bound to a Role that can `get` and `list` Secrets and `list`
Pods in its namespace, and the token Secret names that ServiceAccount in an
annotation.

**Deliberate.** The Role lets the bot read every Secret in its namespace. That
over-broad grant is what gives the leak its blast radius in stage 2.

```bash
kubectl -n p18-10-leak create secret generic payments-api-key --from-literal=api-key="$KEY1"
kubectl apply -f leak-workloads.yaml
kubectl -n p18-10-leak rollout status deploy/checkout --timeout=180s
kubectl -n p18-10-leak rollout status deploy/reporter --timeout=180s
```

<!-- gate: output -->
```text
secret/payments-api-key created
serviceaccount/deploy-bot created
role.rbac.authorization.k8s.io/deploy-bot created
rolebinding.rbac.authorization.k8s.io/deploy-bot created
secret/deploy-bot-token created
serviceaccount/checkout created
deployment.apps/checkout created
serviceaccount/reporter created
deployment.apps/reporter created
Waiting for deployment "checkout" rollout to finish: 0 of 1 updated replicas are available...
deployment "checkout" successfully rolled out
Waiting for deployment "reporter" rollout to finish: 0 of 1 updated replicas are available...
deployment "reporter" successfully rolled out
```

The file `leak-workloads.yaml`, complete, with the baseline on both
Deployments:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: deploy-bot
  namespace: p18-10-leak
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: deploy-bot
  namespace: p18-10-leak
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: deploy-bot
  namespace: p18-10-leak
subjects:
  - kind: ServiceAccount
    name: deploy-bot
    namespace: p18-10-leak
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: deploy-bot
---
apiVersion: v1
kind: Secret
metadata:
  name: deploy-bot-token
  namespace: p18-10-leak
  annotations:
    kubernetes.io/service-account.name: deploy-bot
type: kubernetes.io/service-account-token
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: checkout
  namespace: p18-10-leak
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: checkout
  namespace: p18-10-leak
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: checkout
  template:
    metadata:
      labels:
        app.kubernetes.io/name: checkout
    spec:
      serviceAccountName: checkout
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "checkout fingerprint $(printf %s "$API_KEY" | sha256sum | cut -c1-8)"; sleep 5; done'
          env:
            - name: API_KEY
              valueFrom:
                secretKeyRef:
                  name: payments-api-key
                  key: api-key
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: reporter
  namespace: p18-10-leak
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: reporter
  namespace: p18-10-leak
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: reporter
  template:
    metadata:
      labels:
        app.kubernetes.io/name: reporter
    spec:
      serviceAccountName: reporter
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "reporter fingerprint $(sha256sum < /etc/payments/api-key | cut -c1-8)"; sleep 5; done'
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: payments
              mountPath: /etc/payments
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: payments
          secret:
            secretName: payments-api-key
```

The script then reads the token, and builds a function, `leaked`, that runs
`kubectl` as whoever holds that token and nobody else. The token is never
printed. It also builds the repository the token leaked into. One commit adds
`deploy.env` with the token, the next commit deletes the file, and a bare
repository `origin.git` and a clone named `fork` stand for the server and for
a teammate's copy.

```bash
LEAKED=
for i in $(seq 1 30); do
  LEAKED=$(kubectl -n p18-10-leak get secret deploy-bot-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)
  [ -n "$LEAKED" ] && break
  sleep 1
done
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ca.crt
leaked() { kubectl --kubeconfig=/dev/null --server="$SERVER" --certificate-authority="$work/ca.crt" --token="$LEAKED" "$@" 2>&1; }

git init -q deploy-repo
printf 'KUBE_TOKEN=%s\n' "$LEAKED" > deploy-repo/deploy.env
echo "deploy scripts" > deploy-repo/README
git -C deploy-repo add -A && git -C deploy-repo commit -q -m "add the deploy config"
git -C deploy-repo rm -q deploy.env && git -C deploy-repo commit -q -m "remove the token"
git clone -q --bare deploy-repo origin.git
git clone -q "file://$work/origin.git" fork
```

Step 29 looks for the leak. The working tree on disk is clean. The history is
not.

```bash
(cd deploy-repo && echo "files on disk:" && glsum dir . ; echo "exit=$?"; echo "history:" && glsum git .; echo "exit=$?")
```

<!-- gate: output -->
```text
files on disk:
exit=0
history:
  jwt deploy.env:1
exit=1
```

Cleaning the file on disk does not clean the history. Anyone who cloned the
repository before the fix still has the file, and so does the server. The
token value is never printed in any of these steps. The scan shows the rule
name, `jwt`, and the file and line, `deploy.env:1`, and nothing else.

The stages below follow the response order. The script ran the history rewrite
(steps 33 to 35) before the rotation (steps 36 to 38), so the transcript's
step numbers are not in the same order as the stages. In a real response,
rotate first. Each stage names the transcript steps it quotes.

#### Stage 1: is it live? (step 30)

Start with the credential, not the Git history. A leaked token is a risk only
while it still works. Ask the API what the token may do, as the holder of the
token would:

```bash
leaked auth can-i --list -n p18-10-leak | grep -E 'Resources|secrets|pods'
```

<!-- gate: output -->
```text
Resources                                       Non-Resource URLs                      Resource Names   Verbs
secrets                                         []                                     []               [get list]
pods                                            []                                     []               [list]
```

The token can `get` and `list` Secrets in its namespace, and it can `list`
Pods. That is a live credential with reach. Treat it as live until stage 3
shows that it is refused. Chapter 07.03 asks the same question of a finding
with TruffleHog's verified mode, which checks with the issuing service. Here
the issuing service is the API server, so the check is one `kubectl` call.

Ask this first because it is quick and depends on nothing outside the
cluster. If the answer is "nothing", the leak is still worth a record, but it
is no longer urgent.

#### Stage 2: the blast radius (step 31)

The token can read Secrets, so the next question is which Secrets, and which
workloads read them. The reach does not stop at the token's own Secret.
The reason is the Role from step 28, which grants `get` and `list` on every
Secret in the namespace. The token cannot create Pods or Deployments, so the
Pod-create route is not the cause here. A token that could create a Pod or
Deployment would reach the same Secrets indirectly, and Part 8 quotes the
Kubernetes documentation on that.

The lab lists the Secrets the token can read, then finds each Pod that reads
one of them.

```bash
leaked get secrets -n p18-10-leak -o name
kubectl get pods -n p18-10-leak -o json | jq -r --arg s payments-api-key '.items[] | select([.spec.containers[].env[]?.valueFrom.secretKeyRef.name, .spec.volumes[]?.secret.secretName] | index($s)) | "\($s) is read by \(.metadata.labels["app.kubernetes.io/name"])"' | sort
```

<!-- gate: output -->
```text
secret/deploy-bot-token
secret/payments-api-key
payments-api-key is read by checkout
payments-api-key is read by reporter
```

The list has two Secrets. The token's own Secret is one. `payments-api-key` is
the other, and two workloads read it: `checkout` and `reporter`. Both are in
scope, and so is the value, because the leaked token could have read it. Stage
5 rotates it and confirms each consumer picks up the change. The principle is
to inventory what the credential can read, then what those things can read.
The RBAC that decides this is in
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md).

The jq filter is long on purpose. It reads the two forms this lab uses, an
environment variable through `secretKeyRef` and a `secret` volume, on the
containers of running Pods. A query that checks only one misses a consumer.
It is a floor, not a full list. A Pod can also take a Secret from
`envFrom[].secretRef`, from a `projected` volume with a secret source, from
`initContainers` and through `imagePullSecrets`, and a CSI driver can sync a
Secret too. A controller with no running Pod yet is missed as well. On a real
cluster, extend the filter to cover those sources before you trust a count of
readers, because a reader the query misses keeps the old value after a
rotation.

#### Stage 3: revoke at the source (step 32)

Delete the Secret that holds the token. Then do not assume the delete worked.
Poll the API with the leaked token until it is refused. The lab's loop tries
up to 30 times, one second apart, and stops at the first refusal.

```bash
kubectl -n p18-10-leak delete secret deploy-bot-token
for i in $(seq 1 30); do out=$(leaked get secrets -n p18-10-leak -o name); case "$out" in *Unauthorized*) echo "refused after about $i attempt(s): $out"; break ;; esac; sleep 1; done
```

<!-- gate: output -->
```text
secret "deploy-bot-token" deleted from p18-10-leak namespace
refused after about 11 attempt(s): error: You must be logged in to the server (Unauthorized)

check ok: the leaked token is refused after the Secret is deleted
```

The token was not refused at once. It took 11 attempts, so the revoke takes
effect with a delay. A script that checks once and moves on can report a
revoke that has not happened yet. Poll until the answer changes.

The same idea holds at other providers. For a GitHub partner token, GitHub
notifies the provider so that the provider can revoke it (see the push
protection section above). For an AWS access key, set the key to Inactive with
`aws iam update-access-key` before you run `aws iam delete-access-key`, and
reactivate it if something breaks. The [AWS guide on updating access
keys][aws-guide-on-updating-access-key] covers both. Not run: the lab has no
AWS account. Put your own key ID into those commands, and never paste a key
value into a chat or a ticket.

#### Stage 4: did anyone use it? Provider audit logs (cited, not run)

The lab's kind cluster has no API audit policy, so it cannot show who used the
token, and no query can be shown. The three lookups below are cited from the
providers' documentation and not run.

- AWS `aws iam get-access-key-last-used` reports when an access key was last
  used. It answers "is this key in use at all?" and no more.
- AWS CloudTrail: `aws cloudtrail lookup-events --lookup-attributes
  AttributeKey=AccessKeyId,AttributeValue=KEYID` finds the events for one key.
  Event history covers the last 90 days of management events. A lookup takes
  one attribute pair, and an account is limited to two requests per second per
  Region, so a sweep over many keys needs a pause between calls. The
  [CloudTrail CLI guide][cloudtrail-docs] gives the details.
- Google Cloud: the audit log field
  `protoPayload.authenticationInfo.serviceAccountKeyName` holds the name of
  the service account key that made the request, as a full resource name
  without a scheme. The [audit log reference][audit-log-reference] defines it.

The answer decides what you have: an incident, if the key was used by someone
you do not know, or a hygiene fix, if it was not. Look at the window before
the leak was found, and remember the window is limited. An older use does not
appear in a 90-day lookup, so a quiet result does not prove that nothing
happened before it. Do not hold the revoke while you wait for the logs. Revoke
first, then read them.

Chapter [05.08](../05-security/08-audit-detection-and-incident-response.md)
covers the Kubernetes audit side. The detection and response drills are in
chapter
[18.12](12-detection-engineering-and-response-drills.md).

#### Stage 5: rotate, and rotate what it could read (steps 36 to 38)

Issue a replacement credential and check it. The lab creates a second token
Secret for the same ServiceAccount, reads its value without printing it, and
asks the API whether that value can list Secrets. The leaked token gets the
same question.

```bash
kubectl -n p18-10-leak apply -f - <<'EOF'
apiVersion: v1
kind: Secret
metadata:
  name: deploy-bot-token-2
  namespace: p18-10-leak
  annotations:
    kubernetes.io/service-account.name: deploy-bot
type: kubernetes.io/service-account-token
EOF
for i in $(seq 1 30); do NEW=$(kubectl -n p18-10-leak get secret deploy-bot-token-2 -o jsonpath='{.data.token}' | base64 -d); [ -n "$NEW" ] && break; sleep 1; done
echo "new token, can it list secrets: $(kubectl --kubeconfig=/dev/null --server="$SERVER" --certificate-authority="$work/ca.crt" --token="$NEW" -n p18-10-leak auth can-i list secrets 2>&1)"
echo "leaked token, can it list secrets: $(leaked -n p18-10-leak auth can-i list secrets)"
```

<!-- gate: output -->
```text
secret/deploy-bot-token-2 created
new token, can it list secrets: yes
leaked token, can it list secrets: error: You must be logged in to the server (Unauthorized)
```

The Secret holds no pod spec, so the baseline does not apply to it. The
annotation names the ServiceAccount, and the control plane fills in the token.
The new token works, and the leaked one stays dead.

Now rotate what the token could read. `payments-api-key` is in the blast
radius from stage 2. For a real third-party key you rotate at the provider
first and then put the new value into the Secret. The lab skips the provider
and writes a new value, `KEY2`, with the same command shape as the create. The
script prints the fingerprint of the new value, `e2d4306f`, and watches both
consumers for it.

```bash
kubectl -n p18-10-leak create secret generic payments-api-key --from-literal=api-key="$KEY2" --dry-run=client -o yaml | kubectl apply -f - 2>&1 | grep -v '^Warning'
t0=$(date +%s)
wait_log p18-10-leak reporter "$NEWFP" 60 5
echo "file consumer saw the new value after about $(( ($(date +%s) - t0) / 5 * 5 )) seconds"
dlog p18-10-leak reporter
dlog p18-10-leak checkout
```

<!-- gate: output -->
```text
secret/payments-api-key configured
file consumer saw the new value after about 55 seconds
reporter fingerprint e2d4306f
checkout fingerprint dc6050a4
```

The file consumer, `reporter`, picked up the new value after about 55 seconds
in this run. The environment-variable consumer, `checkout`, still shows the
old fingerprint, `dc6050a4`. The delay is not fixed. It ranged from 55 to 75
seconds across the six runs, so wait and check, and do not copy a number from
one run. `fp`, `dlog` and `wait_log` are small helpers in the script. `fp` is
the fingerprint, `dlog` reads the last log line of the newest Pod of a
Deployment so that a Pod still terminating is not read by mistake, and
`wait_log` polls `dlog` until a line holds the fingerprint. `NEWFP` is
`$(fp "$KEY2")`.

```bash
fp() { printf %s "$1" | sha256sum | cut -c1-8; }
dlog() {
  local p
  p=$(kubectl -n "$1" get pods -l "app.kubernetes.io/name=$2" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1)
  [ -n "$p" ] && kubectl -n "$1" logs "$p" --tail=1 2>/dev/null
}
wait_log() { local i; for i in $(seq 1 "$4"); do dlog "$1" "$2" | grep -q "$3" && return 0; sleep "$5"; done; return 1; }
```

Kubernetes documents why the two consumers differ. A Secret volume is updated
in the running Pod, with a delay. An environment variable is set once, when
the container starts. The [Secret documentation][k8s-secrets] gives the delay,
and the [distribute credentials guide][distribute-credentials-guide] says this
about the environment variable:

> If a container already consumes a Secret in an environment variable, a Secret
> update will not be seen by the container unless it is restarted.

So the environment-variable consumer needs a restart. Step 38 does it and
checks for the new value.

```bash
kubectl -n p18-10-leak rollout restart deploy/checkout
kubectl -n p18-10-leak rollout status deploy/checkout --timeout=180s
wait_log p18-10-leak checkout "$NEWFP" 20 3
dlog p18-10-leak checkout
```

<!-- gate: output -->
```text
deployment.apps/checkout restarted
Waiting for deployment "checkout" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "checkout" rollout to finish: 1 old replicas are pending termination...
deployment "checkout" successfully rolled out
checkout fingerprint e2d4306f

check ok: the file consumer logs the new fingerprint
check ok: the restarted env consumer logs the new fingerprint
```

After the restart, `checkout` logs the new fingerprint, `e2d4306f`. Chapter
[05.04][05-04-sec], section 9, compares an environment variable with a mounted
file in use. This stage adds the timing and the restart. Chapter
[15.05][15-05] covers dynamic credentials for values managed outside the
cluster. Part 9 below compares the restart with Reloader.

#### Stage 6: the history rewrite decision (steps 33 to 35)

GitHub's guide on removing sensitive data starts with the credential, not the
history. It says that if the data is a secret, such as a password, token or
credential, you should first revoke or rotate it. It recommends rewriting
history only for data that cannot be revoked or rotated. The [guide][removal]
is the source for the points below. GitHub's secret scanning documentation
says the same thing from the other side: "While you can also remove secrets
from your Git history, this is time-intensive and often unnecessary if you've
already revoked the credential." See the [secret scanning overview][scanning].

The rewrite is a decision, and it can come out three ways:

| Case | Action | Why |
|---|---|---|
| Rotate only | Revoke and replace the credential. Leave the history alone. | The old value is dead. A token, a key or a password is usually this case. |
| Rotate and rewrite | Revoke first, then rewrite the history. | The value is dead, but it still sits in commits that others may have copied. A rewrite removes it from new clones. It cannot reach copies already made. |
| Rewrite because it cannot be rotated | Rewrite the history and accept the cost. | The data has no revoke, for example personal data or a customer file. A rewrite is the only way to remove it from the repository. |

By this table the lab is the first row: it revoked the token in stage 3, so
the value is dead. It rewrites anyway, to show how the rewrite works and what
it leaves behind.

Step 33 rewrites a fresh clone. The flag `--sensitive-data-removal` needs
git-filter-repo 2.47 or later, and the tool refuses to run on a repository
that is not a fresh clone unless you force it. In this mode it keeps the
`origin` remote, which is why step 35 can push.

```bash
git clone -q "file://$work/origin.git" rewrite
(cd rewrite && git filter-repo --sensitive-data-removal --invert-paths --path deploy.env 2>&1 | tr '\r' '\n' | grep -E 'You rewrote|NEXT STEPS|git push --force --mirror'; echo "history now:" && glsum git .; echo "exit=$?")
```

<!-- gate: output -->
```text
You rewrote 2 (of 2) commits.
NEXT STEPS FOR YOUR SENSITIVE DATA REMOVAL:
      git push --force --mirror origin
history now:
exit=0
```

The rewrite dropped `deploy.env` from both commits, and a scan of the
rewritten history is clean. Every commit ID from the first changed commit
onward is new.

Some files have to stay. A config file that must remain in the repository
needs the value replaced, not removed. Step 34 does that with `--replace-text`,
which takes a file of `old==>new` rules. The value comes from the lab's own
variable and is not printed here.

```bash
git clone -q "file://$work/origin.git" rewrite2
printf '%s==>***REMOVED***\n' "$LEAKED" > replace.txt
(cd rewrite2 && git filter-repo --replace-text ../replace.txt >/dev/null 2>&1; echo "filter-repo exit=$?"; echo "history now:" && glsum git .; echo "exit=$?"; git show "$(git rev-list --max-parents=0 HEAD):deploy.env"); rm -f replace.txt
```

<!-- gate: output -->
```text
filter-repo exit=0
history now:
exit=0
KUBE_TOKEN=***REMOVED***
```

The file stays, and the value is now a marker. The scan is clean, and the first
commit shows the marker where the token was.

BFG Repo-Cleaner does the same job and was not run here. Its 1.15.0 release
publishes no SHA-256 for the jar, only `.sha1`, `.md5` and GPG signatures on
Maven Central, and the lab checks every download against a published SHA-256.
The [BFG page](https://rtyley.github.io/bfg-repo-cleaner/) documents
`--replace-text` and `--delete-files`, says it protects the latest commit by
default, and it needs Java. GitHub's guide recommends git-filter-repo and does
not mention BFG.

Step 35 pushes the rewrite. The push is not the end of the job.

```bash
old=$(git -C origin.git rev-list --all | tail -1)
(cd rewrite && git push -q --force --mirror origin 2>&1 | scrub | tail -2)
echo "scan of the server repository, every ref:"; (cd origin.git && glsum git .; echo "exit=$?")
echo "scan of a clone made before the rewrite:"; (cd fork && glsum git .; echo "exit=$?")
echo "old commit still stored on the server: $(git -C origin.git cat-file -t "$old" 2>&1)"
git -C origin.git reflog expire --expire=now --all && git -C origin.git gc -q --prune=now
echo "after a gc on the server: $(git -C origin.git cat-file -t "$old" 2>&1 | head -1)"
```

<!-- gate: output -->
```text
scan of the server repository, every ref:
exit=0
scan of a clone made before the rewrite:
  jwt deploy.env:1
exit=1
old commit still stored on the server: commit
after a gc on the server: fatal: git cat-file: could not get object info
```

The server repository scans clean after the force push. The clone made before
the rewrite still holds the token, and the scan finds it. The old commit is
still stored on the server until the reflog expires and garbage collection
runs. Only then did `git cat-file` stop finding it. On GitHub you cannot run
that collection yourself.

The rewrite does not reach everything. GitHub's guide says that commits stay
reachable by their hashes in cached views on GitHub, that commits in forks
keep their copies, and that you cannot remove sensitive data from other
users' clones. Collaborators must rebase branches made from the old history,
not merge them. A push with `git push --force --mirror` also fails on
`refs/pull/*`, because GitHub marks those refs read-only. Removing cached
views and pull request refs goes through GitHub Support. Leave the values out
of that ticket, and describe the repository and the commits instead. This is
why the rotation in stage 5 is not optional.

#### Runbook checklist

Work the list in order during a leak. Each item names the stage and the
transcript steps that show it.

1. Is it live? Run `auth can-i --list` as the leaked credential. Treat a
   working credential as live. (Stage 1, step 30)
2. Blast radius. List the Secrets the credential can read and the workloads
   that read each one, through both environment variables and volumes.
   (Stage 2, step 31)
3. Revoke at the source. Delete the Secret that holds the token. For an AWS
   access key, deactivate it, then delete it. Poll until the leaked
   credential is refused. (Stage 3, step 32)
4. Provider audit logs. Check the window before the leak was found, and do not
   hold the revoke while you wait. (Stage 4, cited, not run)
5. Rotate. Issue a replacement credential and confirm it works and the leaked
   one is refused. Write a new value to each Secret in the blast radius, and
   restart the consumers that read it from an environment variable. (Stage 5,
   steps 36 to 38)
6. Decide on a rewrite. Rotate first, and rewrite only for data that cannot
   be rotated. Rewrite a fresh clone and force-push with `--mirror`. Then
   expire the reflog and run gc on the server, and scan a clone made before
   the rewrite. (Stage 6, steps 33 to 35)
7. After a rewrite, tell collaborators to rebase, not merge. Ask GitHub
   Support to remove cached views and pull request refs, and leave the values
   out of the ticket. Record the decision and the audit-log result.

### Part 8: where a value leaks, and what reads it back

Step 39 creates two pods in `p18-10-app`. The leaky pod writes the value into
its manifest, in both `env` and `args`. The safe pod reads the same value from
a Secret with `secretKeyRef`, so its manifest holds only a name. Each pod has
its own ServiceAccount, with automount off. The value is built by `fake_lab`
from Part 5:

```bash
LABVAL=$(fake_lab m4k9)
```

The script writes `$LABVAL` into the leaky manifest below. This chapter shows
`demo-secret-<16 characters>` in its place, so no value of that shape is
printed here.

```bash
kubectl -n p18-10-app create secret generic db-credentials --from-literal=password="$LABVAL"
kubectl apply -f leak-points.yaml
kubectl -n p18-10-app wait --for=condition=Ready pod/leaky pod/safe --timeout=180s
```

<!-- gate: output -->
```text
secret/db-credentials created
serviceaccount/leaky created
pod/leaky created
serviceaccount/safe created
pod/safe created
pod/leaky condition met
pod/safe condition met
```

The file `leak-points.yaml` holds both pods, each with the full baseline.
**Deliberate.** The leaky pod writes the value into its manifest:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: leaky
  namespace: p18-10-app
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: leaky
  namespace: p18-10-app
  labels:
    app.kubernetes.io/name: leaky
spec:
  serviceAccountName: leaky
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
      command: ["sh", "-c", "echo \"starting with password $DB_PASSWORD\"; exec sleep 3600", "app"]
      args: ["--api-token=demo-secret-<16 characters>"]
      env:
        - name: DB_PASSWORD
          value: demo-secret-<16 characters>
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 32Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: safe
  namespace: p18-10-app
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: safe
  namespace: p18-10-app
  labels:
    app.kubernetes.io/name: safe
spec:
  serviceAccountName: safe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
      command: ["sh", "-c", "echo \"starting, password fingerprint $(printf %s \"$DB_PASSWORD\" | sha256sum | cut -c1-8)\"; exec sleep 3600"]
      env:
        - name: DB_PASSWORD
          valueFrom:
            secretKeyRef:
              name: db-credentials
              key: password
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 32Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

**Deliberate.** Step 40 shows what `kubectl describe` prints for the leaky pod.
The transcript masks the lab's value as `demo-secret-<16 characters>`
wherever it appears, through the same `mask` helper as step 23. The cluster
printed the value in full, and on your cluster you see it in full.

```bash
kubectl -n p18-10-app describe pod leaky | grep -E -A1 '^ +Args:|^ +DB_PASSWORD:' | mask
```

<!-- gate: output -->
```text
    Args:
      --api-token=demo-secret-<16 characters>
--
      DB_PASSWORD:  demo-secret-<16 characters>
    Mounts:
```

Step 41 runs the same kind of command on the safe pod, and on the Secret
itself:

```bash
kubectl -n p18-10-app describe pod safe | grep -E '^ +DB_PASSWORD:'
kubectl -n p18-10-app describe secret db-credentials | tail -3
```

<!-- gate: output -->
```text
      DB_PASSWORD:  <set to the key 'password' in secret 'db-credentials'>  Optional: false
Data
====
password:  28 bytes
```

The safe pod's describe shows where the value comes from, not the value. The
Secret's describe shows the length of the value and nothing more. The value is
still stored in the Secret, so anyone who can read the Secret can read the
value. Reading the Secret is the access to control.

Step 42 compares what each pod wrote when it started:

```bash
kubectl -n p18-10-app logs leaky | mask
kubectl -n p18-10-app logs safe
```

<!-- gate: output -->
```text
starting with password demo-secret-<16 characters>
starting, password fingerprint 443f41b1
```

The leaky pod's first log line is the value. The safe pod logs a fingerprint,
eight hex characters that tell you which value it has without showing the
value. That is the pattern to copy: log what identifies the secret, never the
secret.

Step 43 scans what `kubectl` prints for both pods. It runs gitleaks in `stdin`
mode with the lab rule loaded, and counts the non-empty lines the scan prints
for each output:

```bash
for p in leaky safe; do
  for what in "describe pod $p" "get pod $p -o yaml" "logs $p"; do
    printf '%-6s kubectl %-22s findings: %s\n' "$p" "$what" "$(kubectl -n p18-10-app $what 2>&1 | glsum stdin --config demo.toml | grep -c .)"
  done
done
```

<!-- gate: output -->
```text
leaky  kubectl describe pod leaky     findings: 2
leaky  kubectl get pod leaky -o yaml  findings: 4
leaky  kubectl logs leaky             findings: 1
safe   kubectl describe pod safe      findings: 0
safe   kubectl get pod safe -o yaml   findings: 0
safe   kubectl logs safe              findings: 0
```

The leaky pod's output carries the value in all three, and the safe pod's
output is clean in all three. The numbers count findings, not places.
`describe` shows the value twice, under `Args:` and `DB_PASSWORD:`. `get -o
yaml` has more findings than `describe`. A likely reason is that `kubectl
apply` records the manifest in the
`kubectl.kubernetes.io/last-applied-configuration` annotation, which repeats
both places. That is an inference: the final transcript does not show the
annotation. A scan like this is a check on what you publish, not a fix. It
catches a value after it has already been printed.

Those three places are the ones this lab ran. Other places a value can land
are listed below.

| Where the value lands | What the lab saw | Control |
|---|---|---|
| The manifest, in Git | The value in `env` and `args` | `secretKeyRef`, and the scanners in Parts 2 to 4 |
| `kubectl describe pod` | The value under `Args:` and `DB_PASSWORD:` (2 findings) | A reference, not a value |
| `kubectl get pod -o yaml` | 4 findings on the leaky pod. The last-applied annotation is the likely extra source (inference) | No value in the spec |
| Container logs | The value on the first log line (1 finding) | Log a fingerprint |
| The Secret itself | Length only, `28 bytes`, in `describe secret` | Limit who can read the Secret |
| CI logs | Not run here, cited below | Do not print secrets |
| Traces and span attributes | Not run here, cited below | Redact before export |
| LLM prompts and tool results | Not run here, cited below | Keep secrets out of prompts |

CI logs need care. GitHub Actions "automatically redacts the contents of all
GitHub secrets that are printed to workflow logs", but "this redaction is not
guaranteed". It matches the exact value, so structured data, such as a JSON
document holding the secret, can get past it. See [GitHub's secrets
guide][github-s-secrets-guide] and [the secure use
reference][the-secure-use-reference]. The safe habit is to never print the
value at all, in any step.

Traces are the same problem. Spans carry attributes, and an attribute can hold
a header or a query string that contains a token. The guide's own collector
config deletes authorization, cookie, API-key and Set-Cookie headers before
export, in [13.09][13-09]. The lab did not run a collector, so that is cited
from the chapter, not run.

LLM prompts are the newest of these. OWASP's LLM02:2025 covers sensitive
information disclosure, including "security credentials", leaving an LLM
application through its output. A value pasted into a prompt, or returned by a
tool, can reach a model's output or a log of the conversation. The lab did not
run a model. See [OWASP LLM02:2025][owasp-llm02-2025].

Creating a Pod is enough to read Secrets. The Kubernetes docs say that
"anyone who is authorized to create a Pod in a namespace can use that access
to read any Secret in that namespace; this includes indirect access such as
the ability to create a Deployment." The Secret is also stored unencrypted in
etcd by default. Review who can create Pods in a namespace before you decide
who can read its Secrets. The RBAC rules are in
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md), and the Secret
document is at
[Kubernetes Secrets](https://kubernetes.io/docs/concepts/configuration/secret/).

### Part 9: Reloader against a plain restart

A Secret read as an environment variable keeps its old value until the
container starts again. This part restarts the same Deployment two ways. The
first is a plain `kubectl rollout restart`. The second is Reloader, a
controller that edits a Deployment's pod template when a Secret or ConfigMap
named in its annotation changes.

Reloader is a third-party controller that will get rights in the cluster, so
check its chart before you install it. The chart repository publishes a digest
for each chart file. Download the file and compare its SHA-256 with the digest
the index lists. The index is at
https://stakater.github.io/stakater-charts/index.yaml.

Step 44 does that check.

```bash
curl -sSfL -o reloader-2.2.21.tgz https://stakater.github.io/stakater-charts/reloader-2.2.21.tgz
echo "b2582810fd6b0e663d6a15097cde8f4e2c9208da759f1a09352ed077284489e4  reloader-2.2.21.tgz" | sha256sum -c
curl -sSfL https://stakater.github.io/stakater-charts/index.yaml | grep -c "digest: b2582810fd6b0e663d6a15097cde8f4e2c9208da759f1a09352ed077284489e4" | sed 's/^/index.yaml lists this digest times: /'
```

<!-- gate: output -->
```text
reloader-2.2.21.tgz: OK
index.yaml lists this digest times: 1
```

The file's SHA-256 is the digest the index lists, and the index lists it once.
The lab ran these commands on Linux, where `sha256sum` is installed. The
chart is version 2.2.21, and its appVersion is v1.4.25.

Step 45 installs Reloader in a namespace of its own, `p18-10-reloader`, and
points it at one other namespace, `p18-10-app`. The scope matters. Reloader
can read every Secret in the namespaces it watches, so an install that watches
the whole cluster would let it read every Secret in the cluster. The values
file keeps `watchGlobally` at `false` and lists `p18-10-app` under
`namespaces`. With those two settings the chart creates a namespaced Role and
RoleBinding in the watched namespace, and no ClusterRole.

The values file also pins the image by digest and sets the container's
security context. The chart's default for that context is empty, so the lab
sets it. The NetworkPolicy allows TCP 443 and 6443 to any destination, and DNS
to `kube-system`. All other egress from the Reloader namespace is denied. Both
files are printed here in full, so the reader can see what gets applied.

```bash
cat reloader-values.yaml reloader-netpol.yaml
```

<!-- gate: output -->
```text
fullnameOverride: reloader
image:
  repository: ghcr.io/stakater/reloader
  tag: v1.4.25
  digest: sha256:db8b1818f5da373ab85c05b30220fcae80a9ac0532052e6d68a6a5999111f18f
reloader:
  watchGlobally: false
  namespaces: [p18-10-app]
  readOnlyRootFileSystem: true
  deployment:
    securityContext:
      runAsNonRoot: true
      runAsUser: 65534
      runAsGroup: 65534
      seccompProfile:
        type: RuntimeDefault
    containerSecurityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities:
        drop: ["ALL"]
    resources:
      requests:
        cpu: 10m
        memory: 64Mi
      limits:
        memory: 256Mi
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: reloader-egress
  namespace: p18-10-reloader
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - ports:
        - protocol: TCP
          port: 443
        - protocol: TCP
          port: 6443
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
```

Apply the policy, install the chart with the values file, then read back the
image and the RBAC the install created.

```bash
kubectl apply -f reloader-netpol.yaml
helm install reloader reloader-2.2.21.tgz --namespace p18-10-reloader -f reloader-values.yaml --wait --timeout 180s 2>&1 | grep -E '^(NAME|STATUS)'
kubectl -n p18-10-reloader get deploy reloader -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n p18-10-app get role reloader-role -o jsonpath='{range .rules[*]}{.resources} {.verbs}{"\n"}{end}'
echo "ClusterRoles with reloader in the name: $(kubectl get clusterrole -o name | grep -c reloader)"
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/reloader-egress created
NAME: reloader
NAMESPACE: p18-10-reloader
STATUS: deployed
ghcr.io/stakater/reloader@sha256:db8b1818f5da373ab85c05b30220fcae80a9ac0532052e6d68a6a5999111f18f
["secrets","configmaps"] ["list","get","watch"]
["deployments","daemonsets","statefulsets"] ["list","get","update","patch"]
["cronjobs"] ["list","get"]
["jobs"] ["create","delete","list","get"]
["events"] ["create","patch"]
ClusterRoles with reloader in the name: 0
```

The image runs by digest, `db8b1818...f18f`, which is the digest of the
v1.4.25 image index on GHCR. The Role in `p18-10-app` is namespaced, and it is
the only access Reloader gets there. Its first rule reads Secrets and
ConfigMaps, which is why the scope matters. The count of ClusterRoles with
`reloader` in the name is 0.

The two namespaces were created in step 27, so the commands above assume
they exist.

Step 46 sets up the test. A Secret named `rotate-demo` holds one key,
`api-key`. Two Deployments, `plain` and `reloaded`, read that key as an
environment variable. Only `reloaded` carries the Reloader annotation. This
fragment shows where the annotation goes, on the Deployment's own metadata:

```yaml
metadata:
  annotations:
    secret.reloader.stakater.com/reload: "rotate-demo"
```

The lab creates the Secret from `KEY1`, the same throwaway string as in
Part 7, and applies `rotate-demo.yaml`.

```bash
kubectl -n p18-10-app create secret generic rotate-demo --from-literal=api-key="$KEY1"
kubectl apply -f rotate-demo.yaml
kubectl -n p18-10-app rollout status deploy/plain --timeout=180s
kubectl -n p18-10-app rollout status deploy/reloaded --timeout=180s
kubectl -n p18-10-app get deploy reloaded -o jsonpath='{.metadata.annotations.secret\.reloader\.stakater\.com/reload}{"\n"}'
```

<!-- gate: output -->
```text
secret/rotate-demo created
serviceaccount/plain created
deployment.apps/plain created
serviceaccount/reloaded created
deployment.apps/reloaded created
Waiting for deployment "plain" rollout to finish: 0 of 1 updated replicas are available...
deployment "plain" successfully rolled out
deployment "reloaded" successfully rolled out
rotate-demo
```

The file `rotate-demo.yaml`, complete. The two Deployments differ only in
their names and in the annotation on `reloaded`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: plain
  namespace: p18-10-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: plain
  namespace: p18-10-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: plain
  template:
    metadata:
      labels:
        app.kubernetes.io/name: plain
    spec:
      serviceAccountName: plain
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "plain fingerprint $(printf %s "$API_KEY" | sha256sum | cut -c1-8)"; sleep 5; done'
          env:
            - name: API_KEY
              valueFrom:
                secretKeyRef:
                  name: rotate-demo
                  key: api-key
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: reloaded
  namespace: p18-10-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: reloaded
  namespace: p18-10-app
  annotations:
    secret.reloader.stakater.com/reload: "rotate-demo"
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: reloaded
  template:
    metadata:
      labels:
        app.kubernetes.io/name: reloaded
    spec:
      serviceAccountName: reloaded
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4 # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "reloaded fingerprint $(printf %s "$API_KEY" | sha256sum | cut -c1-8)"; sleep 5; done'
          env:
            - name: API_KEY
              valueFrom:
                secretKeyRef:
                  name: rotate-demo
                  key: api-key
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 16Mi
            limits:
              memory: 32Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Step 47 rotates the Secret and waits. The lab prints a short fingerprint of
each value, so the log shows which value a container holds without showing the
value itself. The new value's fingerprint is `e2d4306f`. The helper functions
`wait_log` and `dlog` are part of the lab script. Their bodies are not printed
in this part.

```bash
kubectl -n p18-10-app create secret generic rotate-demo --from-literal=api-key="$KEY2" --dry-run=client -o yaml | kubectl apply -f - 2>&1 | grep -v '^Warning'
t0=$(date +%s)
wait_log p18-10-app reloaded "$NEWFP" 40 3
echo "annotated Deployment logs the new fingerprint after about $(( ($(date +%s) - t0) / 3 * 3 )) seconds"
dlog p18-10-app reloaded
dlog p18-10-app plain
echo "ReplicaSets: reloaded $(kubectl -n p18-10-app get rs -l app.kubernetes.io/name=reloaded --no-headers | wc -l | tr -d ' '), plain $(kubectl -n p18-10-app get rs -l app.kubernetes.io/name=plain --no-headers | wc -l | tr -d ' ')"
kubectl -n p18-10-reloader logs deploy/reloader 2>&1 | grep -i 'rotate-demo' | tail -2 | cut -c1-220
```

<!-- gate: output -->
```text
secret/rotate-demo configured
annotated Deployment logs the new fingerprint after about 3 seconds
reloaded fingerprint e2d4306f
plain fingerprint dc6050a4
ReplicaSets: reloaded 2, plain 1
time="2026-12-21T22:05:59Z" level=info msg="Changes detected in 'rotate-demo' of type 'SECRET' in namespace 'p18-10-app'; updated 'reloaded' of type 'Deployment' in namespace 'p18-10-app'"
```

<!-- gate: output -->
```text
check ok: Reloader rolled the annotated Deployment
check ok: the unannotated Deployment still runs the old value
```

The annotated Deployment picked up the new value after 3 seconds in this run.
Runs 2 to 4 took 3, 3 and 33 seconds, so the chapter promises no fixed time.
Expect anything from a few seconds to about half a minute. The Reloader log
line shows what it did. It found the change in `rotate-demo` and updated the
`reloaded` Deployment.

The two ReplicaSet counts show what the update did. The default `env-vars`
strategy adds a dummy environment variable to each container that references
the changed Secret. That changes the pod template, so the Deployment rolls out
a new ReplicaSet. The `plain` Deployment has one ReplicaSet and still runs the
old value.

Step 48 restarts the plain Deployment by hand, to show the other way.

```bash
kubectl -n p18-10-app rollout restart deploy/plain
kubectl -n p18-10-app rollout status deploy/plain --timeout=180s
wait_log p18-10-app plain "$NEWFP" 20 3
dlog p18-10-app plain
```

<!-- gate: output -->
```text
deployment.apps/plain restarted
Waiting for deployment "plain" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "plain" rollout to finish: 1 old replicas are pending termination...
deployment "plain" successfully rolled out
plain fingerprint e2d4306f
```

<!-- gate: output -->
```text
check ok: the restarted plain Deployment logs the new fingerprint
```

Both routes work. The difference is who starts the restart. A plain restart
needs someone or something to run the command after every rotation. Reloader
starts the restart when the Secret changes, so no person has to remember it.

The table below sets out the four ways a new Secret value can reach a
workload, and the limit of each.

| Method | How the new value arrives | Limit |
|---|---|---|
| File mount | The kubelet updates the mounted file after its sync period and cache propagation. | A container that uses a `subPath` mount does not receive automated Secret updates. |
| Rollout restart | `kubectl rollout restart` starts new Pods with the current value. | Someone or a pipeline has to run it after each change. |
| Reloader | A controller watches the Secret and edits the pod template of each annotated workload. | The default `env-vars` strategy edits the pod template. For GitOps, the README describes an annotations strategy as the other option. The lab ran v1.4.25 (chart 2.2.21). Per the README, v1 on `master` is feature-frozen and v2 is released. |
| Dynamic credentials | The workload asks for a short-lived credential as it needs one. | Do not roll a Deployment on each refresh. Chapter [15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md) covers this pattern. |

The sources are the Kubernetes Secret documentation on [volume updates and
`subPath`](https://kubernetes.io/docs/concepts/configuration/secret/), the
[Reloader README](https://github.com/stakater/Reloader/blob/master/README.md),
and the chapter
[15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md).

### Part 10: a secret inventory

The last check is a list of every Secret in the lab namespaces, with its type,
its number of keys and the workloads that read it. The query reads the Pod
list and matches each Secret to the Pods that name it, through an environment
variable or a volume.

Step 49 runs the query. It writes the Pod list to a file first, so the jq
filter can join the two lists.

```bash
kubectl get pods -A -o json > pods.json
kubectl get secrets -A -o json | jq -r --slurpfile pods pods.json '
  .items[] | select(.metadata.namespace | startswith("p18-10-")) | select(.type | startswith("helm.sh/") | not)
  | . as $s
  | ([$pods[0].items[] | select(.metadata.namespace == $s.metadata.namespace)
      | select([.spec.containers[].env[]?.valueFrom.secretKeyRef.name, .spec.volumes[]?.secret.secretName] | index($s.metadata.name))
      | .metadata.labels["app.kubernetes.io/name"]] | unique | join(",")) as $readers
  | [.metadata.namespace, .metadata.name, .type, ((.data | length | tostring) + " key(s)"), (if $readers == "" then "(no pod)" else $readers end)] | @tsv' | sort | column -t -s "$(printf '\t')"
```

<!-- gate: output -->
```text
p18-10-app   db-credentials      Opaque                               1 key(s)  safe
p18-10-app   rotate-demo         Opaque                               1 key(s)  plain,reloaded
p18-10-leak  deploy-bot-token-2  kubernetes.io/service-account-token  3 key(s)  (no pod)
p18-10-leak  payments-api-key    Opaque                               1 key(s)  checkout,reporter
```

Read the output as a list of decisions, one row at a time. `db-credentials` is
read by one Pod and needs no action in this part. `rotate-demo` is read by the
two Deployments from Part 9, one of which Reloader restarts. The
`deploy-bot-token-2` Secret is a legacy ServiceAccount token with no Pod
reading it. It should be deleted if nothing needs it, because a long-lived
token that nobody reads is still a credential that works. The
`payments-api-key` Secret has two readers, so a rotation has to reach both.

The query reads the same two forms as stage 2, so its readers column is also
a floor. It is a snapshot. It does not show who created a Secret, when it last
changed or whether an external system still uses it. The table in the next
section sets out what an inventory should record for each kind of Secret.

### Clean up

Step 50 removes what this run created. It uninstalls Reloader, deletes the lab
namespaces and removes the two lab images. The variable `NS` holds the lab
namespaces. The output shows the three deletions.

```bash
helm uninstall reloader --namespace p18-10-reloader
kubectl delete ns $NS --ignore-not-found --wait=false
docker rmi -f p18-10/bad:lab p18-10/good:lab >/dev/null && echo 'both images removed'
```

<!-- gate: output -->
```text
release "reloader" uninstalled
namespace "p18-10-leak" deleted
namespace "p18-10-app" deleted
namespace "p18-10-reloader" deleted
both images removed
```

Deleting a namespace removes its Secrets. It does not revoke the values in
them. If a value was real, rotate it at its source first, as the earlier parts
of this chapter describe.

## The inventory table

The query in Part 10 lists what exists. A real inventory also records how each
secret moves and who answers for it. Use the table below as a method: one row
per type of secret, six columns, filled from the system's own records. The
cells below hold only what this chapter, its lab or a chapter it links shows.
A cell that says "decide" is for your team to fill, and an unknown owner is a
finding in its own right.

| Type | Where it lives | How it reaches the workload | How it rotates | Who reads it | Owner |
|---|---|---|---|---|---|
| API key from a third party | A Secret. In the lab, `payments-api-key` | An environment variable (`checkout`) or a file (`reporter`) | At the provider, then the new value into the Secret. A file consumer sees it in about a minute, an environment consumer after a restart (Part 7) | `checkout`, `reporter` | decide |
| Database credential | A Vault-issued Secret ([15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md)). In the lab, `db-credentials` | A file mount, so the app re-reads it (15.05). The lab's `safe` pod uses an environment variable | Dynamic credentials change on every refresh (15.05) | `safe` in the lab | decide |
| Signing key | The identity provider holds the private key, and services verify with the public JWKS ([13.04](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md)) | Not in the lab | decide | decide | decide |
| TLS certificate | decide | decide | decide | decide | decide |
| CI credential | decide. Chapter [18.08](08-the-pipeline-as-a-target.md) covers the pipeline side | decide | decide | decide | decide |
| ServiceAccount token | A legacy token is a Secret. In the lab, `deploy-bot-token-2`. A TokenRequest token is projected and short-lived ([05.01](../05-security/01-authn-authz-rbac.md)) | A TokenRequest token is mounted by the kubelet. No Pod reads `deploy-bot-token-2` | A legacy token lasts until its Secret is deleted (Part 7). A TokenRequest token expires | No Pod in the lab | decide |
| Image pull secret | decide | decide | decide | decide | decide |
| A secret that Reloader watches | A Secret. In the lab, `rotate-demo` | An environment variable | A new value, then Reloader or a restart (Part 9) | `plain`, `reloaded` | decide |

Two rows need more than the table gives. A ServiceAccount token Secret is a
legacy mechanism for long-lived ServiceAccount credentials. Since Kubernetes
v1.22 the recommended approach is the short-lived, rotating TokenRequest
token, according to the [Secret documentation][k8s-sa-token-secrets]. Part
10's query showed `deploy-bot-token-2` with no reader, and a legacy token
nobody reads is still a credential that works. The CI credential row points at
chapter [18.08](08-the-pipeline-as-a-target.md), which covers the pipeline
side.

For the delivery patterns that put a secret into a cluster without keeping
it in Git, such as SOPS, Sealed Secrets, the CSI driver, Vault Transit and
`PushSecret`, see chapter
[11.11](../11-advanced-production-patterns/11-secret-delivery-patterns.md).

## Cited, not run

Each item below is cited and not run. None of them ran in the lab, and each
says why.

- **Push protection and alerts.** Not run. Push protection for a repository
  needs GitHub Secret Protection, or a public repository, and a real secret
  pattern. The lab stands in a server-side pre-receive hook to show the same
  mechanism. See the [push protection docs][push-protection-docs].
- **Provider audit-log queries.** Not run. The queries need a cloud account,
  and the kind cluster in the lab has no API audit policy, so it cannot show a
  key-usage query. The provider references are AWS [CloudTrail
  lookup][cloudtrail-docs] and the [Google Cloud audit log
  fields][audit-log-reference].
- **BFG Repo-Cleaner.** Not run. BFG 1.15.0 is on Maven Central with `.sha1`,
  `.md5` and GPG signature files but no SHA-256, and the lab rule is to check
  each download against a published SHA-256. The lab used
  [git-filter-repo][git-filter-repo] instead.
- **CI log masking and `pull_request_target`.** Not run here. GitHub redacts
  secrets in workflow logs, but the redaction "is not guaranteed". See the
  [secure use reference][the-secure-use-reference]. The pipeline side,
  including `pull_request_target`, is in chapter
  [18.08](08-the-pipeline-as-a-target.md).
- **Traces and LLM prompts.** Not run. The lab did not run a collector or a
  model. Chapter [13.09][13-09] has the collector's redaction. This chapter
  read it and did not rerun it. The upstream citation for prompts is [OWASP
  LLM02:2025, Sensitive Information Disclosure][owasp-llm02-2025].
- **`detect-secrets audit`.** Not run. The audit command labels results
  interactively, and the lab's script does not do that. The
  [README](https://github.com/Yelp/detect-secrets/blob/v1.5.0/README.md)
  describes it.
- **`docker build --secret` with `env=`, and SSH mounts.** Not run. The lab
  used a file secret mount, not the `env=` form, which mounts the secret as an
  environment variable, and not an SSH mount. Both are described in the
  [Docker secrets docs](https://docs.docker.com/build/building/secrets/).

## How it works under the hood

This section explains what each tool does when the workflow above runs. Each
point is cited to its upstream source. Where the lab saw the same behaviour,
the step number is given.

**Gitleaks baselines.** A gitleaks finding carries a fingerprint in the form
`commit:file:rule:line`. The
[gitleaks README](https://github.com/gitleaks/gitleaks/blob/v8.30.1/README.md)
gives an example of that shape, and a `.gitleaksignore` file lists such
fingerprints. A baseline is any gitleaks report passed with `--baseline-path`,
and gitleaks ignores the old findings it contains. The README does not say
what a baseline is compared on. The lab observed that a report written with
`--redact`, which replaces each value with `REDACTED`, still suppressed the
old finding (step 7), so the comparison does not need the secret value and
the file can be committed without it. The line number ends the fingerprint, so
a finding that moves to another line has a new fingerprint, and an ignore
entry for the old one no longer matches. Review ignore entries after large
refactors.

**detect-secrets baselines.** `detect-secrets scan` writes a JSON file with a
`plugins_used` list. The lab's run used 27 plugins at version 1.5.0. Each
result records `filename`, `hashed_secret`, `is_verified`, `line_number` and
`type`. The baseline stores a hash of each secret, not the value. It also
stores the line number. The README says the tool "avoids the overhead of
digging through all git history", so it checks the files you have, not the
history. A history scan needs a different tool, such as gitleaks in `git`
mode.

**The pre-receive hook.** Git runs `pre-receive` once per push, "just before
starting to update refs on the remote repository"
(see the [githooks page](https://git-scm.com/docs/githooks)). The pushed
objects sit in a quarantine area while the hook runs, and the caveats are
described under "Quarantine Environment" in git-receive-pack. The hook reads
one line per ref on stdin, in the form `<old-oid> SP <new-oid> SP <ref-name>`.
An all-zero old name means the ref is new. A non-zero exit refuses every ref
in the push, and the hook's output goes back to the client through
`git send-pack`. The hook sees the commits being pushed. It does not see the
client's working tree or its hooks.

**BuildKit secret mounts.** `RUN --mount=type=secret,id=NAME` makes the secret
available at `/run/secrets/NAME`. The
[Docker build secrets page](https://docs.docker.com/build/building/secrets/)
says it is "temporarily available inside the build container, for the duration
of the build instruction". The same page says build arguments and environment
variables are inappropriate for secrets "because they persist in the final
image". The page does not say in so many words that a mount never reaches an
image layer, so check the image instead of trusting the Dockerfile. The lab's
good image had no `/run/secrets` directory, and no layer held the token.
`docker history` shows the `RUN` command text but not the `--mount` flag.

**git-filter-repo.** The `--sensitive-data-removal` mode (alias `--sdr`)
fetches all refs, tracks the first changed commit, and prints the steps that
follow. The [git-filter-repo manual][git-filter-repo] says that all commit IDs
from the first changed commit onward are modified. Every commit after the
first change gets a new ID, and the old IDs stop being the branch tips. In
normal use the tool removes the `origin` remote to discourage pushing back. In
this mode the lab found `origin` still set, so the force push could run (step
35).

The rewrite cannot reach other copies. Forks, other clones and cached views on
the hosting service keep the old commits. The [GitHub removal guide][removal]
says the same. In step 35 a clone made before the rewrite still held the token
after the force push, and the server kept the old commit until its reflog was
expired and garbage collected.

**Secret volumes and environment variables.** The kubelet updates a Secret
volume eventually. The delay can be as long as the kubelet sync period plus
the cache propagation delay, with the default change-detection strategy
`Watch` (see the [Secrets concept][k8s-secrets]). A container that mounts a
Secret with `subPath` "does not receive automated Secret updates". An
environment variable never changes in a running container. The [distribute
credentials task][distribute-credentials-guide] says a container that reads a
Secret in an environment variable "will not be seen by the container unless it
is restarted". In step 37 the file-mounted reader saw the new value after
about 55 seconds. Over six runs the delay was between 55 and 75 seconds. The
environment-variable reader kept the old value.

**Legacy ServiceAccount tokens.** A `kubernetes.io/service-account-token`
Secret holds a long-lived token. Since v1.22 the [Kubernetes
docs][k8s-sa-token-secrets] recommend the short-lived, rotating TokenRequest
token instead. Deleting the Secret stops the token being accepted, but not at
once. In step 32 the leaked token was refused after about 11 one-second
attempts. The control plane also removes the token when its ServiceAccount is
deleted, as the [ServiceAccount task][serviceaccount-task] describes.

**Reloader.** Reloader watches Secrets and ConfigMaps. When an annotated
Secret changes, it changes the pod template of the Deployment that names it.
With the default `env-vars` strategy it adds a dummy environment variable to
each container that references the Secret. That forces a rolling update. The
[Reloader README](https://github.com/stakater/Reloader/blob/master/README.md)
describes the strategy. In step 47 the annotated Deployment logged the new
value after about 3 seconds. A second ReplicaSet appeared, and the plain
Deployment kept the old value until a manual restart.

## Production notes

Where a note rests on a source, it links to it. The rest is this guide's own
practice.

> **In production:** turn on push protection and secret scanning for the
> whole organization, not repository by repository. Push protection on
> organization-owned private repositories needs GitHub Secret Protection. See
> [About push protection][push-protection-docs].

> **In production:** delegate bypass. By default anyone with write access can
> bypass push protection by giving a reason. Each bypass opens an alert and an
> audit-log event. Delegated bypass lets named reviewers approve bypass
> requests, and an exemption should be rare and reviewed.

> **In production:** add the organization's own token patterns as custom
> patterns. A scanner that knows only the public patterns misses the internal
> credential types that matter most.

> **In production:** the history sweep runs on a schedule, with SARIF output.
> Name an owner for the SARIF results and say how often the owner
> reads them. [05.09](../05-security/09-running-security-on-a-platform-team.md)
> makes the same point: a scanner that flags findings nobody reads becomes
> noise.

> **In production:** every baseline has an owner and a review date. A baseline
> freezes existing findings. An unowned baseline becomes an allowlist that
> nobody reviews. Write the reason for each entry next to it, in the same
> triage record that
> [05.09](../05-security/09-running-security-on-a-platform-team.md) describes.

> **In production:** never rely on the client hook. `git commit --no-verify`
> skips it, and a clone that was never set up has no hook at all. The
> server-side check, pre-receive or push protection, is the backstop. Keep
> the client hook as a fast path for the developer.

> **In production:** use TokenRequest tokens, not legacy `service-account-token`
> Secrets. A TokenRequest token is short-lived and rotates. A legacy token
> lasts until someone deletes its Secret, and the lab showed that deleting it
> is not instant (step 32).

> **In production:** scope Reloader. The chart's scoped mode, with
> `watchGlobally: false` and a `namespaces` list, creates a Role and a
> RoleBinding in each listed namespace and no ClusterRole. Pin the image by
> digest. A cluster-wide Reloader can restart workloads in every namespace.

> **In production:** dynamic credentials and Reloader do not mix. A password
> that rotates every 30 minutes would roll every annotated Deployment every
> 30 minutes, and each roll restarts work in flight. Read such a credential
> from a file that the app refreshes, or from a sidecar that does the same.
> Do not use an environment variable for it.

> **In production:** keep audit logs long enough to answer "when was this key
> last used?". CloudTrail event history covers the last 90 days of management
> events, and lookups are limited to two requests per second per account and
> Region. For a longer window, send a trail to storage. See the
> [CloudTrail lookup guide][cloudtrail-docs].
> The lab cannot show this query. It has no cloud account and no API audit
> policy.

> **In production:** rotate everything the credential could read, not only
> the credential. The leaked token in the lab could also read a second Secret
> in its namespace, so that Secret was rotated too (step 37). Find that set
> with an access check before the incident, not during it.

> **In production:** a history rewrite needs a freeze and a fork plan. Stop
> pushes to the repository while the rewrite runs. List every fork, and give
> each its own removal request. Collaborators must rebase their branches onto
> the rewritten history, not merge the old one back in. Pull request refs are
> read-only, and removing cached views goes through GitHub Support. Leave the
> value itself out of the ticket.

## Quick Reference

Adopt gitleaks on a legacy repository. The baseline is any earlier report,
and `--redact` keeps the values out of the file you commit:

```bash
gitleaks git . --redact --report-format json --report-path .gitleaks-baseline.json --exit-code 0
git add .gitleaks-baseline.json && git commit -m "adopt gitleaks: baseline of the existing findings"
gitleaks git . --redact --baseline-path .gitleaks-baseline.json
```

Adopt detect-secrets. The hook blocks a secret that is not in the baseline,
and `# pragma: allowlist secret` excuses one line you have read:

```bash
detect-secrets scan > .secrets.baseline
detect-secrets-hook --baseline .secrets.baseline $(git ls-files)
detect-secrets-hook --baseline .secrets.baseline $(git diff --staged --name-only)
```

The server-side check. Install this as `hooks/pre-receive` in the bare
repository. `glsum` is the lab's wrapper from step 13, which runs gitleaks
with redacted output and returns its exit code. Use your scanner's command
line in its place:

```sh
#!/bin/sh
zero=0000000000000000000000000000000000000000
while read old new ref; do
  [ "$new" = "$zero" ] && continue
  if [ "$old" = "$zero" ]; then range="$new --not --all"; else range="$old..$new"; fi
  if ! glsum git . --log-opts="$range"; then
    echo "pre-receive: refused $ref, a secret is in the pushed commits" >&2
    exit 1
  fi
done
```

The history sweep, which writes SARIF for an owner to triage. `$work` is a
directory outside the repository:

```bash
gitleaks git . --no-banner --no-color --log-level error --redact --report-format sarif --report-path "$work/gitleaks-sweep.sarif"
```

Build an image with a secret that never enters a layer. The mount is read
from the file given with `src=`, and the Dockerfile reads it in one `RUN`:

```bash
docker build -q -f Dockerfile.good --secret id=api_token,src=token.txt -t p18-10/good:lab .
```

```dockerfile
FROM busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4
RUN --mount=type=secret,id=api_token \
    echo "token has $(wc -c < /run/secrets/api_token) bytes" > /etc/build-note
```

Remove a file from every commit, or replace a value in every commit. Run
these in a fresh clone, read the manual first, and expect every commit ID to
change. The two commands are alternatives, so run each in its own fresh clone,
because filter-repo refuses a second run on a clone that is not fresh:

```bash
# Remove a file from every commit
git filter-repo --sensitive-data-removal --invert-paths --path deploy.env

# Or replace a value in every commit, in a different fresh clone
printf '%s==>***REMOVED***\n' "$LEAKED" > ../replace.txt
git filter-repo --replace-text ../replace.txt
rm -f ../replace.txt
```

After the force push, expire the reflog and collect garbage on the server, so
the old commit leaves its storage:

```bash
git -C origin.git reflog expire --expire=now --all && git -C origin.git gc -q --prune=now
```

Check the Reloader chart against the digest its index publishes before you
install it, then give the Deployment the annotation:

```bash
curl -sSfL -o reloader-2.2.21.tgz https://stakater.github.io/stakater-charts/reloader-2.2.21.tgz
echo "b2582810fd6b0e663d6a15097cde8f4e2c9208da759f1a09352ed077284489e4  reloader-2.2.21.tgz" | sha256sum -c
```

```yaml
metadata:
  annotations:
    secret.reloader.stakater.com/reload: "rotate-demo"
```

The inventory query is in Part 10, step 49. It joins the Secret list to the
Pod list with `jq`, so each Secret shows its type, its key count and its
readers.

Runbook checklist for a leaked credential:

1. Confirm the credential is live, and what it can do, before you act.
2. List the Secrets it can read and the workloads that read them. Those are
   in scope too.
3. Revoke at the source: delete the Secret or disable the key. Retry the
   leaked credential in a loop until it is refused, and record the time.
4. Check the provider's audit log for use of the key, and how far back it
   goes.
5. Rotate the credential and every other Secret it could read. Restart the
   workloads that read a rotated value from an environment variable.
6. Only then decide on a history rewrite. A rewrite does not undo the leak.
   If you rewrite, force-push, scan the server and every clone you can reach,
   and note the clones you cannot reach.
7. Record the decision in the alert or the incident record.

## Test your understanding

1. **Security.** A pre-commit hook passed on a developer's machine, and the
   secret still reached the server. Name two ways, and the control that
   closes both.

    <details><summary>Show answer</summary>

    The developer committed with `--no-verify`, which skips the
    hook (step 15), or the clone never had the hook installed, because hooks
    are not copied with the repository. A server-side check, push protection
    on GitHub or a pre-receive hook, runs whatever the client did and refuses
    the push (step 16).

    </details>

2. **Security.** A key leaked five minutes ago, and the team has already
   rewritten history. What is still exposed, and what do you do next?

    <details><summary>Show answer</summary>

    The key, if it was not revoked: the rewrite does nothing to the
    credential. Clones and forks made before the rewrite, cached views on the
    host and `refs/pull/*` still hold the old commits (step 35 showed a clone
    made before the rewrite still holding the token). Next, revoke the key at
    its provider, check the audit log for use, and rotate whatever the key
    could read.

    </details>

3. **Security.** Why revoke before you rewrite? What does GitHub's guide say?

    <details><summary>Show answer</summary>

    Revocation makes the leaked value useless wherever it was
    copied. A rewrite takes time, cannot reach every copy and leaves the
    credential working. The removal guide says to "first revoke or rotate the
    secret" and to rewrite only for data that cannot be revoked or rotated.

    </details>

4. A baseline has 400 findings. The team commits it and calls it done. What
   has happened, and how do you prevent it?

    <details><summary>Show answer</summary>

    The baseline has become an allowlist: it hides the 400
    findings, and nobody owns or reviews them. Give each entry an owner, a
    reason and an expiry date, as 05.09 does for exceptions, so the finding
    returns to the queue when the date passes. New findings still fail, which
    is the point of a baseline, but the 400 need a plan to shrink.

    </details>

5. `docker history` shows no token in the good image. Is that proof? What else
   do you check?

    <details><summary>Show answer</summary>

    It is not proof. `docker history` lists the build commands, and
    BuildKit does not even record the `--mount` flag (step 23). A `RUN` that
    copied the mounted secret into a file would leave a layer that holds the
    value without showing it in the command text. The lab did not run that
    case, so this is reasoning, not evidence. Unpack every layer and
    search the files, and run a scanner on them, as step 24 does. Check that
    the mount is absent at run time too, as step 25 does.

    </details>

6. A teammate says `kubectl describe` is safe because Secrets are base64. Is
   it?

    <details><summary>Show answer</summary>

    No, and it depends on how the value got into the Pod. A literal
    in `env` or `args` prints in full under `describe` (step 40), so it is
    not about base64 at all. A `secretKeyRef` prints only the Secret's name and
    key, and `describe secret` prints only a length (step 41). Base64 is an
    encoding, not encryption (see
    [Part 03 ch.02](../03-config-and-storage/02-secrets.md)), so whoever can
    read the Secret can read the value.

    </details>

7. Choose between an environment variable, a file and Reloader for a database
   password that changes every 30 minutes.

    <details><summary>Show answer</summary>

    A file that the app re-reads. An environment variable never
    changes until the container restarts (step 37). Reloader would roll the
    Deployment every 30 minutes, which is the mix that 15.05 warns against.

    </details>

8. **Security.** The token's Secret was deleted, and the token still worked
   for a few seconds. How do you prove it is revoked?

    <details><summary>Show answer</summary>

    Poll the credential until it is refused, and record the first
    refusal. Step 32 did this: the token was refused on the 11th attempt, one
    second apart. A single check just after the delete would have passed a
    token that still worked.

    </details>

9. Where do you look to decide whether a leaked AWS key was used, and how far
   back?

    <details><summary>Show answer</summary>

    In the provider's audit log. For AWS, `get-access-key-last-used`
    gives the last use, and CloudTrail `lookup-events` by access key finds the
    events. Event history covers the last 90 days of management events, so
    older use needs a trail that was stored for longer. The lab cannot show
    this: it has no cloud account, and its kind cluster has no API audit
    policy.

    </details>

10. Why can the lab not show push protection, and what did it show instead?

    <details><summary>Show answer</summary>

    Push protection needs a GitHub repository with GitHub Secret
    Protection enabled, or a public repository, and a real secret pattern to
    trigger it. Pushing a secret-shaped string to a repository you do not
    control is not done here. The lab ran a local pre-receive hook, which
    refuses the push before the ref moves (step 16). It is the same mechanism
    and none of GitHub's partner patterns, bypass reasons or alerts.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.7 "Secret Management" (encryption
  at rest, KMS, rotation). The guide cites the same chapter in
  [05.04](../05-security/04-secrets-and-cluster-hardening.md).
- Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.25 _Secure Configuration_.
- [CWE-798, Use of Hard-coded Credentials][cwe798]
- [GitHub: about push protection][push-protection-docs]
- [GitHub: removing sensitive data from a repository][removal]
- [gitleaks README, v8.30.1][gitleaks-readme]
- [detect-secrets README, v1.5.0][detect-secrets-readme]
- [git-filter-repo manual, v2.47.0][git-filter-repo]
- [Git hooks](https://git-scm.com/docs/githooks)
- [Docker build secrets](https://docs.docker.com/build/building/secrets/)
- [Kubernetes Secrets][k8s-secrets]
- [Distributing credentials securely][distribute-credentials-guide]
- [Configure service accounts for Pods][serviceaccount-task]
- [Reloader README](https://github.com/stakater/Reloader/blob/master/README.md)
- [AWS: updating access keys][aws-guide-on-updating-access-key]
- [AWS CloudTrail: view events with the CLI][cloudtrail-docs]
- [Google Cloud: audit log reference][audit-log-reference]

[05-04-sec]: ../05-security/04-secrets-and-cluster-hardening.md#9-in-use-an-environment-variable-against-a-mounted-file
[11-05]: ../11-advanced-production-patterns/05-secrets-at-scale.md
[13-09]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md
[15-05]: ../15-day-to-day-production-ops/05-production-secrets-vault-eso.md
[audit-log-reference]: https://docs.cloud.google.com/logging/docs/reference/audit/auditlog/rest/Shared.Types/AuditLog
[aws-guide-on-updating-access-key]: https://docs.aws.amazon.com/IAM/latest/UserGuide/id-credentials-access-keys-update.html
[cloudtrail-docs]: https://docs.aws.amazon.com/awscloudtrail/latest/userguide/view-cloudtrail-events-cli.html
[cwe2025]: https://cwe.mitre.org/top25/archive/2025/2025_cwe_top25.html
[cwe798]: https://cwe.mitre.org/data/definitions/798.html
[detect-secrets-readme]: https://github.com/Yelp/detect-secrets/blob/v1.5.0/README.md
[distribute-credentials-guide]: https://kubernetes.io/docs/tasks/inject-data-application/distribute-credentials-secure/
[git-filter-repo]: https://github.com/newren/git-filter-repo/blob/v2.47.0/Documentation/git-filter-repo.txt
[github-s-secrets-guide]: https://docs.github.com/en/actions/concepts/security/secrets
[gitleaks-readme]: https://github.com/gitleaks/gitleaks/blob/v8.30.1/README.md
[k8s-sa-token-secrets]: https://kubernetes.io/docs/concepts/configuration/secret/#serviceaccount-token-secrets
[k8s-secrets]: https://kubernetes.io/docs/concepts/configuration/secret/
[owasp-llm02-2025]: https://genai.owasp.org/llmrisk/llm022025-sensitive-information-disclosure/
[push-protection-docs]: https://docs.github.com/en/code-security/secret-scanning/introduction/about-push-protection
[push-protection-from-the-command]: https://docs.github.com/en/code-security/secret-scanning/working-with-secret-scanning-and-push-protection/working-with-push-protection-from-the-command-line
[removal]: https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository
[resolving-alerts]: https://docs.github.com/en/code-security/secret-scanning/managing-alerts-from-secret-scanning/resolving-alerts
[run-6-on-github-actions]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50907959087
[scanning]: https://docs.github.com/en/code-security/secret-scanning/introduction/about-secret-scanning
[serviceaccount-task]: https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/
[the-secure-use-reference]: https://docs.github.com/en/actions/reference/security/secure-use
