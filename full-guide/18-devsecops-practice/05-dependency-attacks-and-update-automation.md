# Dependency attacks and update automation

> Chapter 07.03 scans what your project already depends on and pins its
> actions and images. This chapter asks the questions it does not: is a new
> dependency real, who may publish under its name, what runs when it is
> installed, and who is allowed to move a pin.

**Estimated time:** ~40 min read · ~5 min hands-on (the lab is scripted and
ran in under 2 minutes on a runner)

**Prerequisites:** [Part 05 ch.03](../05-security/03-supply-chain.md): SBOMs,
image scans and digest pins ·
[Part 07 ch.03](../07-delivery/03-cicd-pipeline.md): the pipeline gates and
pinned actions ·
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md): the
exceptions habit

**You'll know after this:**

- name the four parts of a dependency, and the attack that uses each one
- show pip choosing a public 99.0.0 over an internal 1.2.0, and the index
  setting that stops it
- show the Go checksum database refusing a proxy that serves altered bytes,
  and say what `GOSUMDB=off` and `GOPRIVATE` change
- say what an install script can do, why npm 12 blocks it by default, and why
  a vulnerability scanner reports a clean result for a package that runs one
- check a new dependency's name and release history before it is added, which
  is the check to put on an agent's pull request
- write a Renovate policy with a cooldown and an auto-merge rule, validate it,
  and read its output

<!-- tags: security, supply-chain, dependencies, dependency-confusion, typosquatting, slopsquatting, npm, pip, go-modules, renovate, dependabot -->

## Why this exists

Part 05 ch.03 and Part 07 ch.03 cover what the guide does to its images and
its pipeline. They scan the packages the project already uses. They pin the
actions and the images it runs. Neither asks the questions that come before a
package is used. Nothing checks whether a new dependency is the package its
name suggests. Nothing asks who may publish under that name, or what code runs
when the package is unpacked. And nothing says who may move a pin from one
version to another.

Those gaps are where dependency attacks happen. On 9 February 2021 Alex
Birsan published a write-up that named one of them "dependency confusion". A
package with the same name as an internal one is published to a public index,
and the installer takes the public copy. He reports that it worked against
more than 35 organisations across npm, PyPI and RubyGems
([write-up][birsan], with [press coverage][bleeping] of it). The pip
documentation makes the same point: using `--extra-index-url` to find packages
outside the main index is unsafe for this reason ([pip install][pip-install]).

The guide's own example shows the update side of the same gap. The file
`examples/bookstore/ci/dependabot.yml` is configured to keep dependencies
current, but it has never been run
([07.03](../07-delivery/03-cicd-pipeline.md)). The lab ran Renovate in local
mode over the Bookstore example files and compared what it found with the
directories the Dependabot file lists. The file names 4 of the 9 Dockerfile
directories, and 3 of the 5 `go.mod` files (lab step 37, run in full in Part
7):

<!-- gate: output -->
```
-- Dockerfiles found: 9; directories listed for docker: 4
-- found, but not in dependabot.yml for docker:
/ci/fixtures/vulnerable
/ml/serve
/ml/tracking
/ml/train
/operator
-- go.mod files found: 5; directories listed for gomod: 3
-- found, but not in dependabot.yml for gomod:
/ci/fixtures/vulnerable
/operator
```

`ci/fixtures/vulnerable` is a service that is broken on purpose, so the
pipeline can prove its scanners still catch what they should
([its README](../examples/bookstore/ci/fixtures/vulnerable/README.md)). Leaving
it out of a bot is correct. The other directories are real gaps. A bot that is
configured but does not cover every manifest leaves the uncovered ones to drift
without anyone seeing it. Coverage is the first thing to check, and the rest
of this chapter depends on it.

## Mental model

A dependency has four parts. Each one can be attacked, and each control in
this chapter checks one of them:

- **A name.** What the manifest asks for, such as an npm package
  name or a Go module path. Attacks here include a near-copy of a popular
  name (typosquatting), a private name that a public index also serves
  (dependency confusion), and a name an AI assistant invented that someone
  later registers (slopsquatting).
- **A place that answers to the name.** A registry, index or module proxy.
  The question is which one, and whether it serves the same bytes every time.
- **A file.** The archive that comes back, identified by a hash or an
  integrity value. An attacker who can change the bytes for a version that
  was already approved has altered the file, not the name.
- **Code that may run on unpack.** An install script or a build hook. Some
  ecosystems run it as soon as the package is installed, before anyone reads
  the code.

The controls map onto those parts. An allowlist and an existence check cover
the name. One index covers the place. A hash or a checksum database covers
the file. Disabling install scripts covers the code that runs on unpack. The
fifth control is time. A cooldown holds a new release back for a fixed
period, so the ecosystem has time to find and remove a bad version before any
bot or developer takes it. A cooldown does not replace the other four. It
gives them time to work.

The rest of the chapter takes these in the order a package reaches the
pipeline: name, place, file, code, update, and then the pipeline that builds
and ships the result.

## Threats and controls

Each row names one way a dependency reaches the build without being what it
claims to be. The control is the check that closes that path. Part 05 ch.03
covers the same question for images (a moved tag, an unsigned digest) and
nothing in it covers a package name, so most of the topics below go deeper in
this chapter and not in an earlier one.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Typosquat: a near-copy of a popular name is installed | Allowlist of approved names, and a check that the name exists and has a release history | This chapter, Parts 1 and 5 |
| Dependency confusion: a public package shadows a private name | One index per install, never two; private scopes owned on the public registry | This chapter, Part 2; [14.12](../14-eks-in-production-a-to-z/12-supply-chain-security.md) for the cloud side |
| Altered bytes: the file for an approved version changes | Hash pins (`go.sum`, `--require-hashes`, npm integrity) checked at install | This chapter, Parts 3 and 6 |
| Install-time code: a script runs when the package is unpacked | No install scripts by default; an explicit approval for each one that needs it | This chapter, Part 4 |
| Invented name (slopsquatting): a model suggests a package that does not exist, and an attacker registers it | Check the name against its registry before it is added to a manifest | This chapter, Part 5 |
| Poisoned update: a bot or developer takes a new release that is malicious | A cooldown on new releases, and a policy that says what the bot may merge | This chapter, Part 7 |
| Third-party chart or image: a release from outside the project is trusted as is | Pin by digest; verify chart provenance before install | [01.01](../01-core-workloads/01-pods.md#baseline-image-digest), [05.03](../05-security/03-supply-chain.md), [07.01](../07-delivery/01-packaging-helm.md); this chapter, Part 8 |
| Pipeline compromise: the build or its tokens are used to publish | Pinned actions, least-privilege tokens and the gates in the pipeline | [07.03](../07-delivery/03-cicd-pipeline.md), [15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md), [18.08](08-the-pipeline-as-a-target.md) |

The rows for typosquatting and confusion are checked in the registry and the
installer. The rows for altered bytes and install-time code are checked when
the package is fetched and unpacked. The poisoned update row is checked by
the bot's policy and cooldown, and the invented-name row by a registry lookup
before the name is ever added.

Two real cases show why the controls are needed, and the next section tells
each in full. A Go typosquat, `github.com/boltdb-go/bolt`, kept serving a
backdoor from the Go module mirror after its Git tag was rewritten to a clean
version, so an audit of the repository found nothing. Its advisory arrived more
than three years after the version was published. A 2025 study of code written
by language models found a hallucinated-package rate of at least 5.2% for
commercial models and 21.7% for open-source ones, and a name that does not
exist yet is a name an attacker can register.

## Diagrams

The chain below runs from a name in a manifest to the pipeline that builds
the release. Each arrow is a check that can refuse the package. Earlier
refusals are cheaper than later ones, and a package refused at the name step
never reaches the code that would run. The parts of the lab that exercise
each link are marked.

```mermaid
flowchart LR
  A["Name in a manifest"] --> B["Allowlist and existence check<br/>(Parts 1 and 5)"]
  B --> C["Resolve: one index, checksum database<br/>(Parts 2 and 3)"]
  C --> D["Fetch: hash or integrity check<br/>(Parts 3 and 6)"]
  D --> E["Unpack: install scripts off unless approved<br/>(Part 4)"]
  E --> F["Update bot: cooldown and policy<br/>(Part 7)"]
  F --> G["Pipeline: gates before anything ships<br/>(07.03)"]
```

The first two links decide whether the name is real and where it comes from.
The resolve link checks that the name comes from one index, and that the
checksum database agrees with what the index serves. The fetch link checks the
bytes against a hash. The unpack link decides whether code may run. The update
bot holds a new release for the cooldown, then opens a change only if the
policy allows it. The pipeline then runs its own gates on the result.

Part 8 sits beside the chain, not in it. It is the check an adopter runs on a
third-party chart before the chart enters the repository at all.

## How the attacks work

A dependency attack does not need to break into your code. It waits for your
build to fetch or run something you did not mean to. The attacker picks the
place it happens: a name that looks like the one you wanted, a name your tool
searches before the one you wanted, a version a mirror keeps serving after its
source was cleaned up, a package that an AI assistant invented, or a script
that runs during install, before any test does.

Each path has its own control, so this section takes them one at a time. The
order runs from names, to registries, to code that runs at install. The last
subsection explains why a vulnerability scanner does not close that gap, and
the controls after it are the ones that do.

Four controls answer most of what follows: pin every version, give each name
one trusted source, check that a release is old enough and real before you
take it, and run only the install scripts someone approved. You will meet each
of them again below. Ranking the findings a scanner does produce is the
subject of
[18.04](04-vulnerability-management-at-scale.md), and the build pipeline as a
target is [18.08](08-the-pipeline-as-a-target.md).

### Typosquatting

A typosquat is a package published under a name one character or word away
from a popular one. It relies on a typo in a path someone copies, or on a name
that looks right in a list. The Go module proxy case shows that a typosquat
can outlive the first check that should have caught it.

In February 2025, Socket reported that `github.com/boltdb-go/bolt` was a
typosquat of `github.com/boltdb/bolt`. The version that matters is v1.3.1,
published in November 2021 with a backdoor. The Go module mirror cached it.
After the cache had it, the Git tag was rewritten to point at a clean version.
A manual audit of the GitHub repository found nothing, but the proxy kept
serving the backdoored code. The full account is in
[Socket's write-up][socket-bolt].

The Go vulnerability database lists the case as [GO-2025-3451][go-2025-3451],
published 2025-02-05, as "a malicious typosquat". That date is more than three
years after the version appeared. Anyone who pulled v1.3.1 in 2022 or 2023 had
no advisory to act on, because none existed yet. Step 21 of the lab shows the
advisory dates from the feed's own records.

The control is the name. Before you add a module path, check who owns it and
which repository it points to, and compare it with the path the project
documents. A typosquat passes `go build`, passes `go mod tidy` and passes a
version check. Only a person reading the path, or a list of approved paths,
stops it. The Go module proxy can enforce such a list, which the next
subsection covers.

The mirror story matters for the same reason. A mirror that caches a version
keeps serving it after the upstream repository changes, so the cache is part
of the trust you extend, not only a speed-up.

### Dependency confusion

Dependency confusion is the same idea aimed at a private name. Your company
publishes a package called `billing-core` to an internal index. An attacker
publishes a public package with the same name and a higher version number. If
your installer searches the public index as well, it can pick the attacker's
copy, because the higher number looks like the newer release.

pip documents this behaviour. It searches every configured index with no
priority, and it takes the best match by version number. Its install guide
calls `--extra-index-url` unsafe for packages that are not in the main
repository, for exactly this reason. The [pip install reference][pip-install]
gives the details.

The fix is one index for each name, and for a private name, an index you
control. A private registry or mirror can serve approved public packages
itself, so the installer never has to ask the public index about a private
name.

npm takes a different route to the same end. You own the scope on the public
registry, so nobody else can publish a package under the same name. npm's
[config reference][npm-config] puts the advice this way:

> You should own your private scope on the public registry so that nobody
> else can publish a package with the same name.

Owning the scope costs one registration. Skipping it leaves a name for anyone
to claim, and the claim only has to beat yours on version number. The lab does
not run this control (see Cited, not run).

### The Go module proxy and the checksum database

Go has three layers, and each one answers a different question.

The first is the module proxy. It serves module versions over a small HTTP
protocol: a list of the versions that exist, and for each version a `.info`
file, a `.mod` file and a `.zip`. The
[GOPROXY protocol][go-proxy] requires a proxy
to serve the same `.mod` and `.zip` content every time it is asked. A proxy
can also act as a gatekeeper and answer 403 for any module that is not on its
approved list. That list is the control for the typosquat above, and the lab
does not run it (see Cited, not run).

The second layer is `go.sum`. It records a hash for each module version your
module depends on. If a hash is missing from `go.sum`, the go command checks
it against the checksum database, unless `GOPRIVATE` or `GONOSUMDB` matches
the module path. The
[authenticating][go-auth] section sets out the
rules. A downloaded module that does not match its `go.sum` line is reported
as a security error, and the go command deletes the file.

The third layer is the checksum database, `sum.golang.org`. It is the global
source of those `go.sum` lines. It is built on a transparent log, a Merkle
tree backed by Trillian, so that anyone can audit what it has published. The
[module mirror post][go-mirror] explains why
the mirror and the database were built together. The mirror caches code that
may no longer be available from its original location. The database is what
lets you check that cached copy against a record others can see.

Three settings let you switch parts of this off, and each one is easy to set
too wide. `GOSUMDB` names the database. `GONOSUMDB` lists path prefixes that
the go command does not check against it. `GOPRIVATE` lists private path
prefixes, and it is the default for `GONOPROXY` and `GONOSUMDB`, as the
[private modules][go-private] section explains.

List your private prefixes and nothing wider. A prefix that matches a public
module is trusted without the database, so a broad pattern quietly removes a
check you believed was running.

`go mod verify` is the command people reach for, and it answers a narrower
question than its name suggests. It hashes each module in the module cache and
compares the result with the hash recorded when that module was first
downloaded. It does not read `go.sum`. A clean run tells you the cache has not
changed since download. It does not tell you that the first download matched
the public record. That job belongs to `go.sum` and the database, which run
when a hash is first added to `go.sum`. A clean `go mod verify` after a bad
first download proves nothing about that download.

### Slopsquatting

Slopsquatting is the name for a path that starts with an AI coding assistant.
The assistant suggests a package that does not exist. An attacker who sees the
same suggestion registers that name and publishes a payload under it. The next
developer who accepts the suggestion and runs the install gets the payload.

How often this happens has been measured. Spracklen et al., in
["We Have a Package for You!"][arxiv] (USENIX
Security 2025), prompted 16 models and collected 576,000 code samples. The
rate of hallucinated packages was at least 5.2% for commercial models and 21.7%
for open-source models. The study found 205,474 unique hallucinated
package names.

The danger is that the name is plausible. A model that invents a package
writes code that looks right, and the name reads like a real library. The
check most people reach for is spelling. Edit distance does not help here. A
typosquat is usually close to a real name, but a made-up name can be a fair
combination of real words with no real neighbour at all. Check existence and
age instead. Each registry answers both questions:

- PyPI: `https://pypi.org/pypi/<name>/json` lists each release with its
  upload time.
- npm: `https://registry.npmjs.org/<name>` has a `time` field that records
  when the package was created.
- Go: the proxy's `$base/$module/@v/list` gives the versions, and each
  version's `.info` file has an optional `Time`.

A name that returns nothing is free to register, which is the attacker's
opening, so a missing name is a stop and not a pass. A name that exists but
was created last week and has one release needs the same review as any new
dependency. Put the check in the install step, before the package reaches a
lockfile, so a person reads the result when the name is new.

### Install-time code, and why a vulnerability scanner misses it

Some attacks need no typo and no invented name. The code is real, the package
is the one you asked for, and the harm happens while it installs or builds.
Two real cases show the range.

The xz backdoor was in the release tarballs of xz 5.6.0 and 5.6.1. It is
recorded as [CVE-2024-3094][nvd-xz], published 2024-03-29, with a CVSS 3.1 base
score of 10.0 from NVD. Andres Freund's post to oss-security, dated 29 March
2024, reports that the upstream repository and the tarballs were both
backdoored. One part existed only in the distributed tarballs. It sat in
`build-to-host.m4`, which was not in git, and it injected an obfuscated script
that ran at the end of `configure`. Anyone who built from the repository did
not get that part. The [oss-security post][oss-xz] is the primary account. A
reader who builds from a tarball has to trust the tarball, and a reader who
builds from git has to trust that git matches it. Neither check is one a
vulnerability scanner can make on your behalf.

Shai-Hulud is the npm case. CISA's [alert of 2025-09-23][cisa-npm] describes a
self-replicating worm that compromised over 500 npm packages. It harvested
GitHub personal access tokens and cloud API keys, published them to a public
repository, and used the stolen npm token to republish other packages. Unit 42
reports that the malicious versions contain a worm that runs a post-install
script. In its [analysis][unit42], a later wave, "Shai-Hulud 2.0" (November
2025), runs at pre-install instead, and falls back to deleting the home
directory when it cannot exfiltrate.

The npm change is the control for this path. npm 12, released 2026-07-08,
blocks dependency install scripts by default. Its install commands skip
`preinstall`, `install` and `postinstall` for any dependency without a
matching entry in `allowScripts`, and they end by listing what they skipped.
The [npm install-scripts page][npm-scripts] has the rules. GitHub's
[changelog entry for the change][gh-npm12] was published on 2026-06-09 and
updated on 2026-06-24. It lists the other defaults that move in the same
release: implicit `node-gyp` rebuilds are blocked, and `--allow-git` and
`--allow-remote` default to none.

Until a team is on npm 12, the older npm does not block install scripts.
npm 11.20.0, which ships with Node 26.13.1, still runs the script and prints a
warning that lists the packages it does not cover. A warning is not a block.
Read it as a to-do list, and do not treat it as protection. Part 4 runs both
versions on the same package.

#### Why a scanner misses it

A vulnerability scanner matches the versions in your lockfile or image against
a feed of advisories. An advisory exists only after someone has found the
problem, and the feed dates the record when it is published. Step 21 of the
lab asks OSV, an advisory feed, about the Go typosquat, an npm package it
records as malicious and the xz CVE. Its output is in Part 4. Three things
stand out in it. Each record carries the date the feed published it, which is
the day the feed learned of the problem. The Go typosquat has a GO record dated
2025-02-05, and the OSV malicious-package record for the same module follows
about six weeks later, on 2025-03-19. The xz record is dated 2024-03-29, the
day the backdoor was reported. A scan run before 2025-02-05 had nothing to say
about the bolt module, because the advisory did not exist yet.

So a scanner is not failing when it stays quiet on a new attack. It is doing
what it can do, which is to report names that a feed has already named. The
controls that work before the record exists act at install, and at the name.

Scanning still belongs in the pipeline. It catches what is already known,
and most of what a team runs into is known. Pair it with the install-time
controls that catch what is not:

- Approve install scripts by name. Under npm 12, each dependency that needs
  its script run gets an entry in `allowScripts`. Everything else stays
  blocked, and the install lists what it skipped.
- Set an age floor. npm's `min-release-age` setting takes a number of days,
  and only versions older than that window install. If the window blocks an
  `npm audit fix`, npm keeps the vulnerable version and exits non-zero. Plan
  for that failure as a visible result, not as something to hide.
- Pin by hash. pip's hash-checking mode installs only files that match a
  hash you recorded. Every requirement and every dependency needs a hash, and
  each must be pinned with `==`. `--require-hashes` forces the mode, so a
  requirement with no hash fails the install. The
  [pip secure-installs guide][pip-secure] covers the setup.
- Keep the Go controls on. Run the proxy with the checksum database enabled,
  and keep the `GOPRIVATE` list to private prefixes. Check each new module
  path against the list your team approved.
- Record what you trusted the first time. Terraform records provider checksums
  in `.terraform.lock.hcl` and refuses a package that matches none of them.
  That is trust on first use, and it is the same idea as `go.sum`: the first
  hash you see becomes the one every later install is held to. The
  [dependency lock file reference][tf-lock] describes it. The lab does not run
  Terraform (see Cited, not run).

A first-use record is only as good as the first download. If the first copy
was the bad one, the lock file faithfully holds the bad hash. That is why the
checksum database and the review of a new path come before the first lock, not
after it.

The image and SBOM work that follows a build is in
[05.03](../05-security/03-supply-chain.md). The pipeline these checks plug
into is in [07.03](../07-delivery/03-cicd-pipeline.md), at its steps 4 and 10.
The CI side of the same risk, including the tj-actions case, is in
[15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md).

## Hands-on: the attacks, and the control that stops each

**Run it with its script.** The blocks below show what
[labs/18-05.sh](../examples/security-lab/labs/18-05.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-05.sh`.

The lab has 10 parts (0 to 9) and 44 steps. Part 0 pins the tools (steps 1 to 5). Parts 1
to 6 each run an attack against fixtures served from a loopback server, and
then the control that stops it. Part 7 runs Renovate on the guide's own files,
Part 8 vets a third-party chart, and Part 9 cleans up.

| Part | Attack or question | Control shown | Steps |
|---|---|---|---|
| 1 | A name one edit away from an approved one | A name check against an allowlist | 6 to 7 |
| 2 | A public package with a higher version than the internal one | One index | 8 to 10 |
| 3 | A changed module, in the cache or from a proxy; a private path sent to a public proxy | `go.sum`, the checksum database, `go mod verify`, `GOPRIVATE` | 11 to 17 |
| 4 | A dependency's install script | npm 12 blocks it; an approval; a cooldown | 18 to 24 |
| 5 | A package an agent invented, or one just published | An existence and age check | 25 to 27 |
| 6 | The registry serves other bytes for the same version | `--require-hashes`, `npm ci` | 28 to 32 |
| 7 | Updates the bot may take, and when | Renovate with a cooldown and a merge policy | 33 to 38 |
| 8 | A chart from outside the project | `helm verify`, a render and a scan, Scorecard | 39 to 43 |

Steps marked deliberate set up an attack or break a control on purpose. The
output blocks are copied from the run's transcript, in order. The transcript
prints a `$` before each command, and the blocks below show the command
without it. A command that spans several lines in the script is shown as it
ran.

### Lab header

- **Tier:** A.
- **Cluster:** none. The lab creates no cluster.
- **Namespace and workload:** none. Nothing is applied to Kubernetes, so there
  is no namespace to label and no workload that needs the baseline. The
  Renovate inputs are files that are read and never applied.
- **Script:** [labs/18-05.sh](../examples/security-lab/labs/18-05.sh).
- **Transcript:** [evidence/18-05.txt][transcript].
  The transcript header still says "a kind cluster of 0 nodes". The generic
  job that records every lab writes that line, and this lab has no cluster.
- **Run:** [run 48650747789][run-main], commit `3fbc270`, on 2026-12-10. The
  lab step took 1m41s on a GitHub Actions runner.
- **Needs, if you run it yourself:** Linux or macOS, Python 3.10 or newer, and
  a container engine for Part 7, which fails without one. The script runs
  `go`, `npm`, `pip` and `trivy` from releases it downloads, and takes `helm`,
  `jq`, `git`, `curl`, `openssl` and `docker` from the machine.
- **Touches:** public registries and APIs, read only: they see package names
  and versions. The payload fixtures write one file in the lab's temporary
  directory, open no connection, and cleanup removes the directory. Run this
  only on a machine you own.

The header of the transcript, lines 1 to 15, is copied here as the job wrote
it:

<!-- gate: output -->
```
# Runner recording for 18-devsecops-practice/05-dependency-attacks-and-update-automation.md.
# It ran on a GitHub Actions runner, not on the lab host. Run URL:
# https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48650747789 (attempt 1)
# Commit: 3fbc2702d39937343a9af20b88cacd9869bc0526
# Tier A: a kind cluster of 0 nodes, Kubernetes  (kind v0.33.0,
# node image pinned by digest in examples/security-lab/kind), kubectl
# v1.37.2, Helm v3.22.1. Node runtime: .
# Host: Ubuntu 26.04.1 LTS, kernel 7.0.0-1024-azure, 4 vCPU, about 16 GiB of
# memory, Docker 29.4.2. Recorded by running
# examples/security-lab/labs/18-05.sh from the workflow lab-on-runner.yml.
# Paths of the runner's checkout and temporary directory are written as
# <repo> and <tmp>. Terminal colour codes are removed, and tabs become spaces
# (tab stops every 4 columns, as the evidence gate reads a chapter's code
# blocks). Nothing else is edited.
#
```

Part 0 pins these releases. Each one was at least 14 days old when chosen, the
same rule the lab applies to the packages it installs, and each is checked
against a published checksum, except where the list says otherwise.

- Go 1.27.4, against the sha256 on its download page.
- Node.js 26.13.1, against `SHASUMS256.txt`. It bundles npm 11.20.0.
- npm 12.2.2, against the sha512 integrity value in the npm registry. npm 12
  publishes no sha256.
- pip 26.3, against the sha256 on PyPI.
- Trivy 0.76.1, against the release checksums.
- Renovate 44.263.5, pinned by its image digest. Only Part 7 uses it.
- Helm v3.22.1 and Python 3.14.4 come from the runner. The lab records their
  versions and does not check them.

pip 26.3.1 and Renovate 45.28.2 were published on 2026-12-10, the day the lab
ran, so the lab does not use them.

The commands below call helpers and variables set in the lab script, so read
them as the script's steps. They are not one-liners to paste into a shell.

**Step 1: Go 1.27.4 from go.dev, against the sha256 on its download page.**

```bash
fetch_verified "https://go.dev/dl/go1.27.4.$goarch.tar.gz" "$GO_SHA" "$tools/go.tgz" && tar -xzf "$tools/go.tgz" -C "$tools" && go version
```

<!-- gate: output -->
```
sha256 7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840  go.tgz  matches the published value
go version go1.27.4 linux/amd64
```

**Step 2: Node.js 26.13.1 against SHASUMS256.txt, then npm 12.2.2 against its
sha512 integrity value.**

```bash
fetch_verified "https://nodejs.org/dist/v26.13.1/node-v26.13.1-$nodearch.tar.gz" "$NODE_SHA" "$tools/node.tgz" && mkdir -p "$tools/node" && tar -xzf "$tools/node.tgz" -C "$tools/node" --strip-components=1 && node --version && npm --version
```

<!-- gate: output -->
```
sha256 518674de2b621728a5e4486f5fb3b7d2900bb3cc4aa97969edaa463db99f9778  node.tgz  matches the published value
v26.13.1
11.20.0
```

```bash
curl -fsSL --retry 3 -o "$tools/npm12.tgz" https://registry.npmjs.org/npm/-/npm-12.2.2.tgz && got="sha512-$(openssl dgst -sha512 -binary "$tools/npm12.tgz" | openssl base64 -A)" && [ "$got" = "$NPM12_SRI" ] && echo "integrity $got matches the registry's value" && mkdir -p "$tools/npm12" && tar -xzf "$tools/npm12.tgz" -C "$tools/npm12" --strip-components=1 && printf '#!/bin/sh\nexec node "%s/bin/npm-cli.js" "$@"\n' "$tools/npm12" >"$tools/bin/npm12" && chmod +x "$tools/bin/npm12" && npm12 --version
```

<!-- gate: output -->
```
integrity sha512-KglgbZyacf7jH+FHuNRqVuCzQi8VhI2a7J87Ix43FsPTuZoGWmIXXGdZtBUOA79vwL+IJREqURVzupA7PsQTcA== matches the registry's value
12.2.2
```

**Step 3: pip 26.3 from PyPI against the published sha256, run straight from
its wheel.**

```bash
fetch_verified "https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl" "$PIP_WHEEL_SHA" "$tools/pip-26.3-py3-none-any.whl" && printf '#!/bin/sh\nexec python3 "%s/pip-26.3-py3-none-any.whl/pip" "$@"\n' "$tools" >"$tools/bin/pip" && chmod +x "$tools/bin/pip" && pip --version | cut -d' ' -f1,2
```

<!-- gate: output -->
```
sha256 f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13  pip-26.3-py3-none-any.whl  matches the published value
pip 26.3
```

**Step 4: Trivy 0.76.1 against the release checksums.**

```bash
fetch_verified "https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_$trivyarch.tar.gz" "$TRIVY_SHA" "$tools/trivy.tgz" && tar -xzf "$tools/trivy.tgz" -C "$tools/bin" trivy && trivy --version | head -1
```

<!-- gate: output -->
```
sha256 c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0  trivy.tgz  matches the published value
Version: 0.76.1
```

**Step 5: the other tools come from this machine, and the lab records their
versions.**

```bash
python3 --version; helm version --short; git --version; jq --version; docker --version
```

<!-- gate: output -->
```
Python 3.14.4
v3.22.1+gd6c1a0e
git version 2.56.1
jq-1.8.1
Docker version 29.4.2, build 055a478
```

### Part 1: a name check against an allowlist

Typosquatting relies on a name that looks like one you already trust. The
check here reads an allowlist of approved names and flags every name that is
not on it. For each flagged name it says how many edits it is from an approved
one.

Step 6 starts the lab server on 127.0.0.1. It is the only server the fixtures
use, and step 44 stops it. It serves two package indexes in the PyPI format, a
small npm registry, a static Go module proxy, and a path that answers 404 and
logs what it was asked for. It computes a file's hash when the file is
requested, so a file replaced on disk is served as the new content, the way a
compromised registry would serve it.

**Step 6: start the lab server on 127.0.0.1, the only server the fixtures
use.**

```bash
mkdir -p "$work/srv/go" "$work/srv/npm" "$work/srv/pypi/internal/files" "$work/srv/pypi/public/files"
python3 "$work/bin/labsrv.py" "$work/srv" >"$work/srv.log" 2>&1 &
SRV_PID=$!; disown
for i in $(seq 1 50); do [ -s "$work/srv/port" ] && break; sleep 0.2; done
BASE=http://127.0.0.1:$(cat "$work/srv/port")
curl -fsS -o /dev/null -w 'lab server answers on loopback: HTTP %{http_code} for a missing path\n' "$BASE/nothing" || true
```

<!-- gate: output -->
```
curl: (22) The requested URL returned error: 404
lab server answers on loopback: HTTP 404 for a missing path
```

The 404 is the server answering for a path that does not exist, so the server
is up.

**Step 7: deliberate: names one edit away from an approved name, and a Go
module path that differs by a word.**

```bash
python3 "$work/bin/depvet.py" --offline --allow "$work/allowlist.txt" pypi:requests pypi:reqeusts pypi:pyyaml pypi:pyyaml-core npm:left-pad npm:lef-pad go:github.com/boltdb/bolt go:github.com/boltdb-go/bolt
```

<!-- gate: output -->
```
ok   pypi:requests: on the allowlist
FAIL pypi:reqeusts: not on the allowlist and 1 edit(s) from requests
ok   pypi:pyyaml: on the allowlist
FAIL pypi:pyyaml-core: not on the allowlist
ok   npm:left-pad: on the allowlist
FAIL npm:lef-pad: not on the allowlist and 1 edit(s) from left-pad
ok   go:github.com/boltdb/bolt: on the allowlist
FAIL go:github.com/boltdb-go/bolt: not on the allowlist and 3 edit(s) from github.com/boltdb/bolt
```

Two of the flagged names are one edit from an approved name: `reqeusts` and
`lef-pad`. The Go path `github.com/boltdb-go/bolt` is three edits from
`github.com/boltdb/bolt`. The Go vulnerability database lists it as
[GO-2025-3451][go-2025-3451], a malicious
typosquat. `pyyaml-core` is not close to any approved name. The check flags it
only because it is not on the list, and it does not say whether the package is
safe.

The check runs with `--offline`, so the decision is made from the names and
the allowlist alone.

### Part 2: dependency confusion with pip

Dependency confusion needs two indexes that answer for the same name. Here the
internal index has version 1.2.0 of `acme-billing-utils`, and the public index
has a 99.0.0 with the same name. pip does not rank the indexes. It searches all
of them and takes the best version it finds, as the
[pip install reference][pip-install] says.
The same reference calls `--extra-index-url` unsafe for a package that is not
in the main index, for this reason.

**Step 8: the internal index has 1.2.0 of an internal package; the public
index has a 99.0.0 with the same name.**

```bash
for idx in internal public; do echo "-- $idx"; curl -fsS "$BASE/pypi/$idx/simple/acme-billing-utils/" | sed -e 's/#sha256=[0-9a-f]*//' -e 's/<br>//' | grep href | sed -e 's/<a href="[^"]*">//' -e 's/<\/a>//'; done
```

<!-- gate: output -->
```
-- internal
acme_billing_utils-1.2.0-py3-none-any.whl
-- public
acme_billing_utils-99.0.0-py3-none-any.whl
```

**Step 9: deliberate: install with --index-url (internal) plus
--extra-index-url (public), the setup pip documents as unsafe.**

```bash
pip install --target "$work/conf/t1" --index-url "$BASE/pypi/internal/simple/" --extra-index-url "$BASE/pypi/public/simple/" acme-billing-utils 2>&1 | grep -E 'Looking in|Downloading|Successfully'
PYTHONPATH="$work/conf/t1" python3 -c 'import acme_billing_utils as m; print("imported:", m.WHO)'
cat "$work/sink.txt"
```

<!-- gate: output -->
```
Looking in indexes: http://127.0.0.1:32981/pypi/internal/simple/, http://127.0.0.1:32981/pypi/public/simple/
  Downloading acme_billing_utils-99.0.0-py3-none-any.whl (1.3 kB)
Successfully installed acme-billing-utils-99.0.0
imported: public 99.0.0
payload ran on import, would send: LAB_FAKE_TOKEN
```

With both indexes configured, pip installs the public 99.0.0, and the import
runs its payload. The payload writes only to the lab's temporary directory,
and the line it writes says the token "would send". Nothing else is shown.

**Step 10: the fix: one index, the internal one, which serves approved public
packages itself.**

```bash
pip install --target "$work/conf/t2" --index-url "$BASE/pypi/internal/simple/" acme-billing-utils 2>&1 | grep -E 'Looking in|Downloading|Successfully'
PYTHONPATH="$work/conf/t2" python3 -c 'import acme_billing_utils as m; print("imported:", m.WHO)'
ls "$work/sink.txt" 2>&1
```

<!-- gate: output -->
```
Looking in indexes: http://127.0.0.1:32981/pypi/internal/simple/
  Downloading acme_billing_utils-1.2.0-py3-none-any.whl (1.1 kB)
Successfully installed acme-billing-utils-1.2.0
imported: internal 1.2.0
ls: cannot access '<tmp>/p18-05.vMcwd9/sink.txt': No such file or directory
```

With one index, the install looks only at the internal index and gets 1.2.0.
The import prints the internal package, and `sink.txt` does not exist.

### Part 3: the Go checksum database against a proxy that lies

Go checks each module against two records. The first is the `go.sum` file in
your module. The second is the checksum database at sum.golang.org, a
transparent log of one hash per module version. A proxy can serve whatever
bytes it likes. The checksum database is what shows the bytes changed, as the
[module authentication reference][go-auth]
describes.

**Step 11: the defaults: the public proxy, then the checksum database.**

```bash
for v in GOPROXY GOSUMDB GONOSUMDB GOPRIVATE; do echo "$v=$(go env $v)"; done
```

<!-- gate: output -->
```
GOPROXY=https://proxy.golang.org,direct
GOSUMDB=sum.golang.org
GONOSUMDB=
GOPRIVATE=
```

The defaults send module downloads to the public proxy and check hashes with
sum.golang.org. `GONOSUMDB` and `GOPRIVATE` are empty, so no module is
exempt.

**Step 12: go mod tidy fills go.sum, asking sum.golang.org to confirm each
hash; go mod verify then checks the module cache.**

```bash
cd "$work/go1" && GOMODCACHE="$work/modcache1" GOFLAGS=-mod=mod go mod tidy && cat go.sum && GOMODCACHE="$work/modcache1" go mod verify
```

<!-- gate: output -->
```
go: downloading github.com/google/uuid v1.6.0
github.com/google/uuid v1.6.0 h1:NIvaJDMOsjHA8n1jAhLSgzrAzy1Hgr+hNrb57e+94F0=
github.com/google/uuid v1.6.0/go.mod h1:TIyPZe4MgqvfeYDBFedMoGGpEw/LqOeaOT+nhxU+yHo=
all modules verified
```

`go mod tidy` writes the two `go.sum` lines for `github.com/google/uuid`
v1.6.0. `go mod verify` does something different. It hashes the module cache
and compares the result with the hashes recorded when each module was first
downloaded. It does not read `go.sum`, as the
[go mod verify reference][go-verify] says.

The transcript writes the word `fails` before the commands in steps 13 to 16,
33 and 40. It is not part of any command, so the blocks leave it out. The `exit=`
lines show each result.

**Step 13: deliberate: change one file in the module cache, then verify
again.**

```bash
cd "$work/go1" && d=$(GOMODCACHE="$work/modcache1" go list -m -f '{{.Dir}}' github.com/google/uuid) && chmod -R u+w "$d" && echo '// changed after download' >>"$d/uuid.go" && GOMODCACHE="$work/modcache1" go mod verify
```

<!-- gate: output -->
```
github.com/google/uuid v1.6.0: dir has been modified (<tmp>/p18-05.vMcwd9/modcache1/github.com/google/uuid @v1.6.0)
exit=1
```

The step appends a comment line to the cached file. `go mod verify` names the
module whose directory changed, and it exits 1.

**Step 14: deliberate: a go.sum line that no longer matches, and an empty
module cache.**

```bash
rm -rf "$work/go2" && cp -R "$work/go1" "$work/go2" && cd "$work/go2" && sed -i.bak '1s/h1:.*/h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=/' go.sum && rm -f go.sum.bak && GOMODCACHE="$work/modcache2" go build ./...
```

<!-- gate: output -->
```
go: downloading github.com/google/uuid v1.6.0
verifying github.com/google/uuid @v1.6.0: checksum mismatch
    downloaded: h1:NIvaJDMOsjHA8n1jAhLSgzrAzy1Hgr+hNrb57e+94F0=
    go.sum:     h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

SECURITY ERROR
This download does NOT match an earlier download recorded in go.sum.
The bits may have been replaced on the origin server, or an attacker may
have intercepted the download attempt.

For more information, see 'go help module-auth'.
exit=1
```

The build downloads the module into an empty cache, compares it with the
`go.sum` line, and stops with a security error.

**Step 15: deliberate: a proxy that serves altered bytes for the same
version.**

```bash
rm -rf "$work/go3" && mkdir "$work/go3" && cp "$work/go1/main.go" "$work/go1/go.mod" "$work/go3/" && cd "$work/go3" && GOPROXY="$BASE/go" GOMODCACHE="$work/modcache3" GOFLAGS=-mod=mod go mod tidy
```

<!-- gate: output -->
```
go: downloading github.com/google/uuid v1.6.0
go: example.com/p18-05/demo imports
    github.com/google/uuid: github.com/google/uuid @v1.6.0: verifying module: checksum mismatch
    downloaded: h1:6ZSty2kI4zm/PvhHt3Ec+JGaI2IQHeeYCa+vEkk6jYY=
    sum.golang.org: h1:NIvaJDMOsjHA8n1jAhLSgzrAzy1Hgr+hNrb57e+94F0=

SECURITY ERROR
This download does NOT match the one reported by the checksum server.
The bits may have been replaced on the origin server, or an attacker may
have intercepted the download attempt.

For more information, see 'go help module-auth'.
exit=1
```

This proxy is the lab server at its `/go` path. The bytes it serves for
v1.6.0 hash differently from the value the checksum server holds. The
checksum server's hash is the one for the original bytes, and `go mod tidy`
refuses the download.

**Step 16: deliberate: the same proxy with the checksum database turned off.**

```bash
rm -rf "$work/go4" && mkdir "$work/go4" && cp "$work/go1/main.go" "$work/go1/go.mod" "$work/go4/" && cd "$work/go4" && GOSUMDB=off GOPROXY="$BASE/go" GOMODCACHE="$work/modcache4" GOFLAGS=-mod=mod go mod tidy; grep 'uuid v1.6.0 ' go.sum; echo "-- the go.sum line that go mod tidy wrote with the checksum database on"; grep 'uuid v1.6.0 ' "$work/go1/go.sum"
```

<!-- gate: output -->
```
go: downloading github.com/google/uuid v1.6.0
exit=0
github.com/google/uuid v1.6.0 h1:6ZSty2kI4zm/PvhHt3Ec+JGaI2IQHeeYCa+vEkk6jYY=
-- the go.sum line that go mod tidy wrote with the checksum database on
github.com/google/uuid v1.6.0 h1:NIvaJDMOsjHA8n1jAhLSgzrAzy1Hgr+hNrb57e+94F0=
```

With `GOSUMDB=off`, the altered bytes are accepted, and `go.sum` records the
hash of the altered module. The line from step 12 is printed last for
comparison. The difference is the point of the step. Turning off the checksum
database removes the check that would have caught the change, as the
[authentication reference][go-auth] describes.

**Step 17: a private module path reaches the proxy unless GOPRIVATE names it.**

The first half of this step is deliberate: it leaves `GOPRIVATE` unset so the
leak shows.

```bash
mkdir -p "$work/go5" && cd "$work/go5" && printf 'module example.com/p18-05/app\n\ngo 1.21\n' >go.mod
: >"$work/srv/requests.log"
GOPROXY="$BASE/gopriv" GOMODCACHE="$work/modcache5" go mod download "$PRIV_MODULE@$PRIV_VERSION" >/dev/null 2>&1
echo "-- proxy log, no GOPRIVATE"; cat "$work/srv/requests.log"; n1=$(wc -l <"$work/srv/requests.log")
: >"$work/srv/requests.log"
GOPRIVATE=git.corp.invalid GOPROXY="$BASE/gopriv" GOMODCACHE="$work/modcache5" go mod download "$PRIV_MODULE@$PRIV_VERSION" >/dev/null 2>&1
echo "-- proxy log, GOPRIVATE=git.corp.invalid"; cat "$work/srv/requests.log"; n2=$(wc -l <"$work/srv/requests.log")
echo "(requests seen by the proxy: $((n1)) without GOPRIVATE, $((n2)) with it)"
[ "$n1" -gt 0 ] && [ "$n2" -eq 0 ]
```

<!-- gate: output -->
```
-- proxy log, no GOPRIVATE
GET /gopriv/git.corp.invalid/platform/billing/@v/v1.0.0.info
-- proxy log, GOPRIVATE=git.corp.invalid
(requests seen by the proxy: 1 without GOPRIVATE, 0 with it)
```

Without `GOPRIVATE`, the proxy logs a request for the private path
`git.corp.invalid/platform/billing`. With `GOPRIVATE=git.corp.invalid`, no
request reaches the proxy. `GOPRIVATE` names a path prefix, and it also turns
off the public checksum lookup for that prefix. The
[private modules reference][go-private] lists
what it covers.


### Part 4: an install script on npm 11 and npm 12

An npm package can run code when it is installed. A `postinstall` script runs
as the user who installs the package, with that user's environment, and a
developer's or a runner's environment is where tokens are kept. Shai-Hulud,
described in "How the attacks work", harvested exactly those. This part
installs one package under npm 11 and npm 12 and shows the difference.

The lab package is `@p18-05-lab/leftpad` 1.0.0. Its `postinstall` script sends
nothing. It writes what it would have sent to a file, and that file holds
`LAB_FAKE_TOKEN`, a fake token. In the lab, `npm` is npm 11.20.0, the version
Node.js 26.13.1 bundles, and `npm12` is npm 12.2.2. The commands use `$work`, a
temporary directory, and `$BASE`, the lab server on 127.0.0.1.

**Step 18: deliberate: install with npm 11.** npm 11 runs the postinstall
script and warns about it afterwards.

```bash
rm -f "$work/sink.txt"; cd "$work/npmfix/app11" && npm install --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$'; echo "-- what the script wrote"; cat "$work/sink.txt"
```

<!-- gate: output -->
```
added 1 package in 192ms
npm warn install-scripts 1 package has install scripts not yet covered by allowScripts:
npm warn install-scripts   @p18-05-lab/leftpad @1.0.0 (postinstall: node scripts/postinstall.js)
npm warn install-scripts
npm warn install-scripts Run `npm install-scripts ls` to review, or `npm install-scripts approve <pkg>` to allow.
-- what the script wrote
would send: LAB_FAKE_TOKEN
```

The warning comes after the script has already run, and the sink file shows
that it did.

**Step 19: the lockfile records which packages have a script.** npm marks
each package in `package-lock.json` that has an install script. Read that list
before anything is installed.

```bash
cd "$work/npmfix/app11" && jq -r '.packages | to_entries[] | select(.value.hasInstallScript) | .key + " " + .value.version' package-lock.json
```

<!-- gate: output -->
```
node_modules/@p18-05-lab/leftpad 1.0.0
```

Keep the lockfile in the pull request, and a reviewer sees each new script in
the diff.

**Step 20: the scanners find nothing.** `npm audit` and Trivy both look for
known advisories, and both report the package that just read the token as
clean.

```bash
cd "$work/npmfix/app11" && npm audit --registry https://registry.npmjs.org/ 2>&1 | tail -3
n=$(trivy fs --quiet --scanners vuln --format json . | jq '[.Results[]?.Vulnerabilities[]?] | length'); echo "vulnerabilities found by trivy fs: $n"
[ "$n" = 0 ]
```

<!-- gate: output -->
```
found 0 vulnerabilities
vulnerabilities found by trivy fs: 0
```

A clean result means no known advisory matches. It says nothing about what the
install script does.

**Step 21: advisories arrive after the fact.** The lab asks OSV about a Go
typosquat, an npm package and the xz CVE, and prints the date each record was
published.

```bash
osv() { curl -fsS -X POST https://api.osv.dev/v1/query -d "{\"package\":{\"name\":\"$1\",\"ecosystem\":\"$2\"},\"version\":\"$3\"}" | jq -r '.vulns[] | "\(.id) published \(.published[0:10]): \(.summary)"'; }
osv github.com/boltdb-go/bolt Go v1.3.1
osv @ctrl/tinycolor npm 4.1.1
curl -fsS https://api.osv.dev/v1/vulns/CVE-2024-3094 | jq -r '"\(.id) published \(.published[0:10]): \(.summary[0:80])"'
```

<!-- gate: output -->
```
GO-2025-3451 published 2025-02-05: Vulnerability in github.com/boltdb-go/bolt
MAL-2025-2545 published 2025-03-19: Malicious code in github.com/boltdb-go/bolt (Go)
MAL-2025-47141 published 2025-09-15: Malicious code in @ctrl/tinycolor (npm)
CVE-2024-3094 published 2024-03-29: Xz: malicious code in distributed source
```

The first two lines are for `github.com/boltdb-go/bolt`, the typosquat from
the Typosquatting section. The third line is `@ctrl/tinycolor` 4.1.1, an npm
package that OSV records as malicious code. The fourth is the xz backdoor,
which was not an npm package. It shows that a backdoor can sit in a release
tarball that the repository does not show.

Each date is the day the feed published the record, and not the day the code
was written. The Go typosquat was published as v1.3.1 in November 2021
([Socket][socket-bolt]), and its first record here is dated 2025-02-05. The
record from the malicious-packages feed for the same module came on 2025-03-19.
A scan run on 2025-01-31 would have found nothing. A feed like this helps after
someone has reported a package. It does not stop an install that happens before
the report, and `npm audit` and Trivy in step 20 are that kind of tool.

**Step 22: npm 12 blocks the script by default.** The same install with npm
12.2.2 does not run it.

```bash
rm -f "$work/sink.txt"; cd "$work/npmfix/app12" && npm12 install --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$'; ls "$work/sink.txt" 2>&1
```

<!-- gate: output -->
```
added 1 package in 448ms
npm warn install-scripts 1 package had install scripts blocked because they are not covered by allowScripts:
npm warn install-scripts   @p18-05-lab/leftpad @1.0.0 (postinstall: node scripts/postinstall.js)
npm warn install-scripts
npm warn install-scripts Run `npm install-scripts ls` to review, or `npm install-scripts approve <pkg>` to allow.
ls: cannot access '<tmp>/p18-05.vMcwd9/sink.txt': No such file or directory
```

npm 12 skips the install scripts of any dependency with no matching entry in
`allowScripts`, and it lists what it skipped. The `ls` at the end is the
check: the sink file was never written ([npm 12 docs][npm-scripts]).

**Step 23: review, approve, rebuild.** A script runs only after someone has read
it and approved it. The lab lists the blocked scripts, approves the lab package,
rebuilds, then does the same for `esbuild` from the public registry.

```bash
cd "$work/npmfix/app12" && npm12 install-scripts ls 2>&1 | grep -v '^$'
npm12 install-scripts approve @p18-05-lab/leftpad 2>&1 | grep -v '^$' | cut -c1-120
jq '.allowScripts' package.json
npm12 rebuild 2>&1 | grep -v '^$'
cat "$work/sink.txt"
echo "-- a package from the public registry gets an entry pinned to the version"
mkdir -p "$work/npmfix/app-real" && cd "$work/npmfix/app-real" && echo '{"name":"app","version":"1.0.0","private":true}' >package.json
npm12 install "esbuild@$ESBUILD_VERSION" 2>&1 | grep -E 'blocked|esbuild@'
npm12 install-scripts approve esbuild 2>&1 | grep -v '^$'
jq '.allowScripts' package.json
```

<!-- gate: output -->
```
1 package has install scripts blocked because they are not covered by allowScripts:
  @p18-05-lab/leftpad @1.0.0 (postinstall: node scripts/postinstall.js)
Run `npm install-scripts approve <pkg>` to allow, or `npm install-scripts deny <pkg>` to deny.
npm warn install-scripts @p18-05-lab/leftpad: approved by name (all versions) because its package-lock.json entry has no
Approved @p18-05-lab/leftpad:
  added @p18-05-lab/leftpad
{
  "@p18-05-lab/leftpad": true
}
rebuilt dependencies successfully
would send: LAB_FAKE_TOKEN
-- a package from the public registry gets an entry pinned to the version
npm warn install-scripts 1 package had install scripts blocked because they are not covered by allowScripts:
npm warn install-scripts   esbuild @0.25.0 (postinstall: node install.js)
Approved esbuild:
  added esbuild @0.25.0
{
  "esbuild @0.25.0": true
}
```

`approve` writes an entry into `allowScripts` in `package.json`, and `rebuild`
runs the scripts now allowed. Only then does the sink file appear. npm approved
the lab package by name, for all versions, and warns about that. The lab cuts
the warning at 120 columns, so the reason is not shown in full. The `esbuild`
entry, from the public registry, is pinned to 0.25.0, the version the lab
installed, and a pinned entry is the one to prefer. A pinned entry written by
hand for the lab package was tried once outside the transcript, so this
chapter makes no claim about it.

**Step 24: deliberate: a cooldown at the package manager.** The lab package
was published seconds ago. A seven-day window leaves no version to install.

```bash
newapp() { rm -rf "$work/npmfix/$1" && mkdir -p "$work/npmfix/$1" && echo '{"name":"app","version":"1.0.0","private":true}' >"$work/npmfix/$1/package.json"; }
newapp app-age && cd "$work/npmfix/app-age" && npm12 install --min-release-age=7 --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$' | sed -n '1,6p'
```

<!-- gate: output -->
```
npm error code ENOVERSIONS
npm error No versions available for @p18-05-lab/leftpad
npm error A complete log of this run can be found in: <tmp>/p18-05.vMcwd9/npm-cache/_logs/2026-12-10T21_23_50_793Z-debug-0.log
```

`--min-release-age` takes days, and npm installs only versions older than the
window. The option is listed with the other npm config settings
([npm config][npm-config]). A cooldown does not prove a package is safe. It
gives registries, feeds and people time to report it before your install
takes it.

### Part 5: an existence and age check on an agent's pull request

An agent that writes code can name a package that does not exist, and someone
can then register that name with code in it. The measured rates are in
Slopsquatting above ([Spracklen et al.][arxiv]). A new name arrives in an
agent's pull request, so the check goes there. The lab builds a small
repository with a `main` branch and an `agent/add-reports` branch. The branch
adds three pinned requirements, and one name is invented. The invented name
starts with `p18-05-`, so it is not a real package.

**Step 25: read the dependencies the pull request adds.** The diff adds three
pinned requirements.

```bash
cd "$work/pr" && git diff -U0 main...agent/add-reports -- requirements.txt | grep '^+[a-zA-Z]'
```

<!-- gate: output -->
```
+pyyaml==6.0.2
+p18-05-flask-sqlalchemy-async==1.4.0
+rich==13.9.4
```

**Step 26: deliberate: check each added name against the registry.**
`depvet.py` reads the PyPI JSON API, `https://pypi.org/pypi/<name>/json`, for
the upload time of each release. It refuses a name that is not in the
registry, a first release younger than `--min-age-days`, and a package with
too few releases.

```bash
cd "$work/pr" && git diff -U0 main...agent/add-reports -- requirements.txt | sed -n 's/^+\([A-Za-z0-9._-]*\)==.*/pypi:\1/p' | xargs python3 "$work/bin/depvet.py" --min-age-days 30
```

<!-- gate: output -->
```
ok   pypi:pyyaml: first release 5640 days ago, 32 release(s)
FAIL pypi:p18-05-flask-sqlalchemy-async: not found in the registry
ok   pypi:rich: first release 2587 days ago, 207 release(s)
```

`pyyaml` and `rich` are established packages, and they pass. The name
`p18-05-flask-sqlalchemy-async` is not in the registry, so the check refuses it.
A reviewer then has a reason to ask where the name came from.

**Step 27: deliberate: the same check on a package that does exist.**
`acme-billing-utils` is the confusion package from Part 2. It is in the public
index, so a name-only check would pass it.

```bash
python3 "$work/bin/depvet.py" --registry pypi="$BASE/pypi/public" --min-age-days 30 pypi:acme-billing-utils
```

<!-- gate: output -->
```
FAIL pypi:acme-billing-utils: first release only 0 day(s) ago (minimum 30); only 1 release(s) (minimum 2)
```

The package is new and has one release, so the check refuses it. The two
thresholds printed here are the minimums the check applied.

This is a name and age check, not malware detection. It does not open the
package or read its code. A patient attacker passes it: register the name, wait
out the window, publish a second release, and the check says ok. It catches an
invented name and a package that was just published. It does not catch a
package built to look old. Pair it with the install controls in Part 4 and the
pinning in Part 6.

Run the check as a required status check on every pull request that changes a
dependency file, so a failure blocks the merge. It has to be in place before the
pipeline built in [07.03](../07-delivery/03-cicd-pipeline.md) merges anything.

### Part 6: hash pinning with pip and npm ci

A pinned version is not a pinned file. A registry, or a proxy in front of it,
can serve different bytes under a version that is already published. A hash
pins the bytes. pip's secure-installs page describes hash-checking mode. In
it, every requirement and dependency needs a hash and must be pinned with
`==`
([pip docs][pip-secure]). The check
is all or nothing, and the steps below show both failures.

The npm steps add `--ignore-scripts`. They test the tarball and the lockfile,
not the script, which Part 4 covered.

**Step 28: hash the file, then install only what matches.** `pip hash`
prints the hash of the wheel. The requirements file pins the version and the
hash.

```bash
pip hash "$work/srv/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl" | tail -1
cat "$work/req-hashed.txt"
pip install --require-hashes --target "$work/hash/t1" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-hashed.txt" 2>&1 | grep -E 'Looking in|Successfully'
```

<!-- gate: output -->
```
--hash=sha256:3166a35787d0d0a626a7582e3a71d87fc0bcb209dcd851236873f9c6dcb785ce
acme-billing-utils==1.2.0 \
    --hash=sha256:3166a35787d0d0a626a7582e3a71d87fc0bcb209dcd851236873f9c6dcb785ce
Looking in indexes: http://127.0.0.1:32981/pypi/internal/simple/
Successfully installed acme-billing-utils-1.2.0
```

The install succeeds because the file matches the hash that was pinned.

**Step 29: deliberate: the registry serves different bytes for the same
version.** The lab changes the file on the index and installs again.

```bash
pip install --require-hashes --target "$work/hash/t2" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-hashed.txt" 2>&1 | grep -v '^$' | sed 's/^ *//' | sed -n '1,8p'
```

<!-- gate: output -->
```
Looking in indexes: http://127.0.0.1:32981/pypi/internal/simple/
Collecting acme-billing-utils==1.2.0 (from -r <tmp>/p18-05.vMcwd9/req-hashed.txt (line 1))
Downloading acme_billing_utils-1.2.0-py3-none-any.whl (1.1 kB)
ERROR: THESE PACKAGES DO NOT MATCH THE HASHES FROM THE REQUIREMENTS FILE. If you have updated the package versions, please update the hashes. Otherwise, examine the package contents carefully; someone may have tampered with them.
acme-billing-utils==1.2.0 from http://127.0.0.1:32981/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl#sha256=f7f8fdb489520e967d0d9b1989e95a67cc842fdf367a5db8e9cec9127c4a16cf (from -r <tmp>/p18-05.vMcwd9/req-hashed.txt (line 1)):
Expected sha256 3166a35787d0d0a626a7582e3a71d87fc0bcb209dcd851236873f9c6dcb785ce
Got        f7f8fdb489520e967d0d9b1989e95a67cc842fdf367a5db8e9cec9127c4a16cf
```

pip stops before it installs anything. The message gives the expected hash and
the one it got. A new version is the ordinary reason to change a hash, and the
fix is to pin the new version and its hash, not to drop the check.

**Step 30: deliberate: a requirement with no hash.** Hash checking applies to
the whole install, so one line without a hash stops it.

```bash
echo 'acme-billing-utils' >"$work/req-nohash.txt"
pip install --require-hashes --target "$work/hash/t3" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-nohash.txt" 2>&1 | grep -v '^$' | sed 's/^ *//' | sed -n '1,6p'
```

<!-- gate: output -->
```
Looking in indexes: http://127.0.0.1:32981/pypi/internal/simple/
Collecting acme-billing-utils (from -r <tmp>/p18-05.vMcwd9/req-nohash.txt (line 1))
ERROR: In --require-hashes mode, all requirements must have their versions pinned with ==. These do not:
acme-billing-utils from http://127.0.0.1:32981/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl#sha256=f7f8fdb489520e967d0d9b1989e95a67cc842fdf367a5db8e9cec9127c4a16cf (from -r <tmp>/p18-05.vMcwd9/req-nohash.txt (line 1))
```

This matters for an agent's changes. A new line without `==` and a hash does not
install quietly. The install fails, and the reviewer sees the line that caused
it.

**Step 31: npm ci installs from the lockfile and checks each integrity value.**
The lab installs the package once to write the lockfile, removes `node_modules`,
and runs `npm ci` with a new, empty cache, so the tarball comes from the
registry.

```bash
newapp() { rm -rf "$work/npmfix/$1" && mkdir -p "$work/npmfix/$1" && echo '{"name":"app","version":"1.0.0","private":true}' >"$work/npmfix/$1/package.json"; }
newapp app-ci && cd "$work/npmfix/app-ci" && npm install --ignore-scripts --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$' | sed -n '1,3p'
jq -r '.packages["node_modules/@p18-05-lab/leftpad"] | "integrity " + .integrity' package-lock.json
rm -rf node_modules && npm ci --ignore-scripts --cache "$work/npm-cache-fresh1" 2>&1 | grep -v '^$' | sed -n '1,3p'
```

<!-- gate: output -->
```
added 1 package in 163ms
integrity sha512-stQIc/8A+I8RodmgWoK3C5CbAYwav6Pslzaszm2xFfPKiIwmZqC+zdv8jmbvHnZCpZRKq6UXE9qbYUUoVc6nqA==
added 1 package, and audited 2 packages in 349ms
found 0 vulnerabilities
```

The lockfile holds the `integrity` value that the tarball must match. The clean
install succeeds, so here the tarball matches.

**Step 32: deliberate: the registry serves a different tarball for the same
version.** The
lab unpacks the 1.0.0 tarball, adds a line to `index.js`, repacks it under the
same name, and runs `npm ci` again with another new cache.

```bash
t="$work/tamper" && rm -rf "$t" && mkdir "$t" && tar -xzf "$work/srv/npm/p18-05-lab-leftpad-1.0.0.tgz" -C "$t" && echo '// replaced on the registry' >>"$t/package/index.js" && tar -czf "$work/srv/npm/p18-05-lab-leftpad-1.0.0.tgz" -C "$t" package
cd "$work/npmfix/app-ci" && rm -rf node_modules
npm ci --ignore-scripts --cache "$work/npm-cache-fresh2" >"$work/ci.out" 2>&1; echo "exit=$?"
grep -E 'EINTEGRITY|checksum failed' "$work/ci.out" | cut -c1-200
ls node_modules 2>&1
grep -q EINTEGRITY "$work/ci.out" || { echo "-- no EINTEGRITY; npm printed:"; cat "$work/ci.out"; false; }
```

<!-- gate: output -->
```
exit=1
npm error code EINTEGRITY
npm error sha512-stQIc/8A+I8RodmgWoK3C5CbAYwav6Pslzaszm2xFfPKiIwmZqC+zdv8jmbvHnZCpZRKq6UXE9qbYUUoVc6nqA== integrity checksum failed when using sha512: wanted sha512-stQIc/8A+I8RodmgWoK3C5CbAYwav6Pslza
ls: cannot access 'node_modules': No such file or directory
```

The exit status is 1, and npm reports `EINTEGRITY`. The value it wanted is the
one from step 31, and the tarball it received does not match. Nothing is
installed, so `node_modules` is absent.

The cache is why the step uses a new one. npm keeps downloaded tarballs in its
cache. A cache that already holds the good tarball can answer the install
without asking the registry, and the changed file would never be compared with
the lockfile. Use a clean cache when a check has to reach the registry, and
keep the lockfile in the repository so a reviewer can see which integrity value
was approved.

For Go, the same job is done by `go.sum` and `go mod verify`, covered in
[Part 3](#part-3-the-go-checksum-database-against-a-proxy-that-lies). The go
command checks new modules against the checksum database.
`go mod verify` checks the module cache against the hashes recorded when each
module was first downloaded, and it does not read `go.sum`
([Go modules reference][go-verify]).

### Part 7: Renovate with a cooldown and a merge policy

The dependency bot that ships with the Bookstore, Dependabot, is configured by
hand and has never run. Renovate has a manager for each of Helm, Kustomize,
Argo CD and Terraform, and it takes a cooldown and a merge rule per kind of
update. That is why this chapter uses it as its one update tool. Pick Dependabot
instead when you want the bot built into GitHub with no extra app or token,
which is how the example file's own header describes it, and your files fit its
ecosystems. This part writes one Renovate policy file, checks it, and runs it
in local mode on the guide's example files before any bot touches a
repository. Steps 33 to 38 of the lab cover it.

The input is the Bookstore example tree and the GKE Terraform example from this
repository, plus two small fixtures for what they lack: a Helm `Chart.yaml`
with one dependency, cert-manager v1.14.0, and an Argo CD Application that
installs the same chart at the same version. The fixtures are files that
Renovate reads. Nothing in this part is applied to a cluster. The policy turns
on five managers (`dockerfile`, `helmv3`, `kustomize`, `argocd` and
`terraform`). It does not turn on the Go modules manager, so the Go side of the
comparison in step 37 is a count of `go.mod` files and not a Renovate result.

Renovate runs from a pinned image. The lab uses
`ghcr.io/renovatebot/renovate:44.263.5`, pinned by its index digest
`sha256:9806d1b4...`. The lab wraps the image in a shell function. It runs the
image as the caller's own user, with all capabilities dropped,
`no-new-privileges`, and the repository mounted read-only:

```bash
renovate_img() { # args after the image: the command to run in /repo
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp --cap-drop ALL --security-opt no-new-privileges \
    -e RENOVATE_CONFIG_FILE=/cfg/global.json -e LOG_LEVEL="${LL:-warn}" \
    -v "$ren/repo:/repo:ro" -v "$ren/cfg:/cfg:ro" -v "$ren/out:/out" -w /repo "$RENOVATE_IMAGE" "$@"
}
```

This is a function in the script, and it is not part of the transcript.
`$ren` is the lab's Renovate directory, and `/out` is the one writable mount.
Step 33 pulls the image, prints its version and runs the config validator in
strict mode against the policy:

```bash
docker pull --quiet "$RENOVATE_IMAGE" | sed 's/.*@/pulled image @/'
renovate_img renovate --version
LL=info fails renovate_img renovate-config-validator --strict
```

<!-- gate: output -->
```
pulled image @sha256:9806d1b444f2b0b57d7c3b882d453b99c7494db07689c2e1abed8e6ae502b271
44.263.5
 INFO: Validating renovate.json
 INFO: Validating /cfg/global.json
 INFO: Config validated successfully against 2 file(s)
exit=0
```

The validator checked two files: the policy, `renovate.json`, and the lab's
global file, which holds the bot host's own settings. Here is the policy, the
file a team commits as `renovate.json`, in full:

```json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "enabledManagers": ["dockerfile", "helmv3", "kustomize", "argocd", "terraform"],
  "argocd": { "managerFilePatterns": ["/^fixture\\/argocd\\/.+\\.yaml$/"] },
  "pinDigests": true,
  "minimumReleaseAge": "7 days",
  "internalChecksFilter": "strict",
  "packageRules": [
    {
      "description": "Base-image rebuilds and digest pins: merge by themselves once the pipeline is green",
      "matchDatasources": ["docker"],
      "matchUpdateTypes": ["digest", "pinDigest"],
      "minimumReleaseAge": "3 days",
      "automerge": true
    },
    {
      "description": "A major version waits a month and is never merged by the bot",
      "matchUpdateTypes": ["major"],
      "minimumReleaseAge": "30 days",
      "automerge": false
    },
    {
      "description": "Cluster state and infrastructure always go through a person",
      "matchManagers": ["helmv3", "argocd", "terraform", "kustomize"],
      "automerge": false
    }
  ]
}
```

Read the policy in four parts:

- **The cooldown.** `minimumReleaseAge` of 7 days is the default wait after a
  release before Renovate proposes it. The key-concepts page calls this a
  dependency cooldown, and it applies per version ([minimum release
  age][renovate-age]).
- **Strict filtering.** `internalChecksFilter` is `strict`. Renovate's docs
  recommend it. A pending release is filtered out, and a pull request is
  skipped unless a version that is not pending exists ([configuration
  options][renovate-config]).
- **Digests.** `pinDigests` is true, so Docker images are pinned by digest. The
  Docker rule waits 3 days for `digest` and `pinDigest` updates, and it is the
  only rule that sets `automerge` to true.
- **Everything else waits, or waits for a person.** Major updates wait 30 days
  and are not merged by the bot. The helmv3, argocd, terraform and kustomize
  managers are never auto-merged.

Renovate has no default file pattern for Argo CD, so the policy names the
fixture files itself. With `strict` set, a release still inside its window is
withheld, so there is no branch and no pull request until it has aged. Renovate
lists it on the dependency dashboard. The other behaviour, where a rule with
`automerge` and a cooldown opens the pull request at once and merges it only
after the age has passed, with a `renovate/stability-days` status check, applies
only when `internalChecksFilter` is `none` or `flexible`
([configuration options][renovate-config]). This policy does not use it, and
the lab does not exercise either behaviour, because local mode opens no pull
requests.

Step 34 is deliberate. It changes one key in a copy of the policy, from
`minimumReleaseAge` to `minimumReleaseAg`, and runs the validator on the copy:

```bash
mkdir -p "$ren/bad" && sed 's/"minimumReleaseAge": "7 days"/"minimumReleaseAg": "7 days"/' "$ren/repo/renovate.json" >"$ren/bad/renovate.json" && chmod -R a+rX "$ren/bad"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp --cap-drop ALL --security-opt no-new-privileges -v "$ren/bad:/bad:ro" -w /bad "$RENOVATE_IMAGE" renovate-config-validator --strict 2>&1 | grep -v '^\s*$' | cut -c1-160 | sed -n '1,12p'
```

<!-- gate: output -->
```
 INFO: Validating renovate.json
ERROR: Found errors in configuration
       "file": "renovate.json",
       "errors": [
         {
           "topic": "Configuration Error",
           "message": "Invalid configuration option: minimumReleaseAg"
         }
       ]
```

The validator rejects the misspelt key by name. Run it in CI, so that a typo in
a key fails the build rather than reaching the bot.

Step 35 runs Renovate in local mode on the example files, with the policy.
Local mode runs in the current directory. It reads the files and reports what
it found. It creates no branches and opens no pull requests, and the Renovate
docs describe the local platform as experimental ([local
platform][renovate-local]).

```bash
renovate_img renovate --platform=local --report-type=file --report-path=/out/policy.json >"$ren/out/policy.log" 2>&1; echo "renovate exit=$?"
jq -r '.repositories.local.packageFiles | to_entries[] | "\(.key)\t\(.value | length) file(s)\t\([.value[].deps | length] | add) dependencies"' "$ren/out/policy.json" | sort
```

<!-- gate: output -->
```
renovate exit=0
argocd  1 file(s)   1 dependencies
dockerfile  9 file(s)   25 dependencies
helmv3  1 file(s)   1 dependencies
kustomize   6 file(s)   19 dependencies
terraform   2 file(s)   6 dependencies
```

The JSON report is summarised with `jq`. It shows one line per manager: the
number of files it found and the number of dependencies in them. The `argocd`
and `helmv3` lines are the two fixtures. The other three managers read the
guide's example files.

Step 36 lists the updates Renovate found, with the cooldown applied. `updates`
is a function in the script that turns the report into one line per dependency.
The columns are the manager, the file, the dependency, its current value, and
then each update with its type, its target version or digest, and `(held)` when
the report marks the update with pending checks. That is the cooldown at work:
the release is younger than the policy allows. The lab filters out the `ml` and
`ci` Dockerfiles from this listing, so the lines below are a subset of the
report.

```bash
updates "$ren/out/policy.json" | grep -Ev '^dockerfile[[:space:]]+bookstore/(ml|ci)/'
```

<!-- gate: output -->
```
argocd  fixture/argocd/cert-manager.yaml    cert-manager    v1.14.0 minor v1.21.3 9ec67938b2981d8b333
dockerfile  bookstore/app/catalog/Dockerfile    docker/dockerfile   1   digest 1 sha256:572cebbc2b15
dockerfile  bookstore/app/catalog/Dockerfile    gcr.io/distroless/static    nonroot digest nonroot sha256:8ce6dd87e982 (held)
dockerfile  bookstore/app/catalog/Dockerfile    golang  1.26.10-alpine  minor 1.27.5 sha256:373193bcdbf0 (held), digest 1.26.10-alpine sha256:87c65a688975 (held)
dockerfile  bookstore/app/orders/Dockerfile docker/dockerfile   1   pinDigest 1 sha256:572cebbc2b15
dockerfile  bookstore/app/orders/Dockerfile gcr.io/distroless/static    nonroot pinDigest nonroot sha256:8ce6dd87e982
dockerfile  bookstore/app/orders/Dockerfile golang  1.26.10-alpine  minor 1.27.5 sha256:373193bcdbf0 (held), pinDigest 1.26.10-alpine sha256:87c65a688975 (held)
dockerfile  bookstore/app/payments-worker/Dockerfile    docker/dockerfile   1   pinDigest 1 sha256:572cebbc2b15
dockerfile  bookstore/app/payments-worker/Dockerfile    gcr.io/distroless/static    nonroot pinDigest nonroot sha256:8ce6dd87e982
dockerfile  bookstore/app/payments-worker/Dockerfile    golang  1.26.10-alpine  minor 1.27.5 sha256:373193bcdbf0 (held), pinDigest 1.26.10-alpine sha256:87c65a688975 (held)
dockerfile  bookstore/app/storefront/Dockerfile docker/dockerfile   1   pinDigest 1 sha256:572cebbc2b15
dockerfile  bookstore/app/storefront/Dockerfile nginx   1.30-alpine minor 1.31 sha256:15306c4d7466 (held), digest 1.30-alpine sha256:f0727776f940 (held)
dockerfile  bookstore/operator/Dockerfile   docker/dockerfile   1   digest 1 sha256:572cebbc2b15
dockerfile  bookstore/operator/Dockerfile   gcr.io/distroless/static    nonroot digest nonroot sha256:8ce6dd87e982 (held)
dockerfile  bookstore/operator/Dockerfile   golang  1.26.10-alpine  minor 1.27.5 sha256:373193bcdbf0 (held), digest 1.26.10-alpine sha256:87c65a688975 (held)
helmv3  fixture/helm/Chart.yaml cert-manager    v1.14.0 minor v1.21.3 9ec67938b2981d8b333
kustomize   bookstore/ml/train/operators/training-operator/kustomization.yaml   ghcr.io/kubeflow/training-v1/training-operator  -   digest - sha256:ab3585175457 (held)
terraform   bookstore/policy/terraform/main.tf  kubernetes  3.4.0   minor 3.6.0
terraform   gke/terraform/versions.tf   google  ~> 6.0  major 8.10.0
```

Three findings come out of this listing:

- **Three Dockerfiles with a missing digest.** The orders and payments-worker
  Dockerfiles pin no digest on any line, and their three base-image lines show
  as `pinDigest` updates, which is Renovate proposing the first digest pin. The
  storefront Dockerfile pins its nginx image but not its `docker/dockerfile`
  syntax line, which shows as `pinDigest` too. Pinning by digest is the
  baseline for third-party images ([01.01][baseline-digest]), and here the bot
  finds the lines that still lack it. The `golang` line has a `minor` update to
  1.27.5 that is held, and the update to its digest is held as well.
- **Held updates.** Eight of the lines shown are marked `(held)`, such as the
  `distroless/static` digest in catalog and operator and the `nginx` update in
  storefront. The release is younger than the window the rule allows. Read a
  hold as a timing signal and not a fault. The `pinDigest` rows for
  `docker/dockerfile` and `distroless/static` carry no `(held)` marker, and the
  `digest` rows for the same images in catalog and operator do. The lab does
  not establish why the two differ. A likely reason is that Renovate's
  key-concepts page says most registries do not expose when a digest was
  published, so it ages a digest update against the release timestamp of the
  matched version ([minimum release age][renovate-age]).
- **A major update that waits for a person.** The google provider in
  `gke/terraform/versions.tf` has a major update to 8.10.0. The line has no
  `(held)` marker, so the cooldown is not what stops it. The major rule sets
  `automerge` to false, so a person merges it.

Step 37 compares the directories Renovate found with the directories in the
guide's Dependabot file, `examples/bookstore/ci/dependabot.yml`. That file is
the anchor of this chapter. The lab lists the Dockerfile directories from the
report and the `go.mod` directories from the repository, and prints what the
Dependabot file leaves out.

```bash
dep="$REPO/full-guide/examples/bookstore/ci/dependabot.yml"
listed() { awk -v want="$1" '/package-ecosystem:/ {eco=$3} /^      - \// && eco==want {print $2}' "$dep" | sort -u; }
jq -r '.repositories.local.packageFiles.dockerfile[].packageFile | sub("^bookstore"; "") | sub("/[^/]*$"; "")' "$ren/out/policy.json" | sort -u >"$work/found-docker.txt"
(cd "$ren/repo/bookstore" && find . -name go.mod | sed -e 's#^\.##' -e 's#/go.mod$##' | sort -u) >"$work/found-gomod.txt"
echo "-- Dockerfiles found: $(wc -l <"$work/found-docker.txt" | tr -d ' '); directories listed for docker: $(listed docker | wc -l | tr -d ' ')"
echo "-- found, but not in dependabot.yml for docker:"; comm -23 "$work/found-docker.txt" <(listed docker)
echo "-- go.mod files found: $(wc -l <"$work/found-gomod.txt" | tr -d ' '); directories listed for gomod: $(listed gomod | wc -l | tr -d ' ')"
echo "-- found, but not in dependabot.yml for gomod:"; comm -23 "$work/found-gomod.txt" <(listed gomod)
```

<!-- gate: output -->
```
-- Dockerfiles found: 9; directories listed for docker: 4
-- found, but not in dependabot.yml for docker:
/ci/fixtures/vulnerable
/ml/serve
/ml/tracking
/ml/train
/operator
-- go.mod files found: 5; directories listed for gomod: 3
-- found, but not in dependabot.yml for gomod:
/ci/fixtures/vulnerable
/operator
```

The Dependabot file lists 4 of the 9 Dockerfile directories and 3 of the 5
`go.mod` directories. The `listed` helper reads the directories under each
`package-ecosystem` block of that file. `/ci/fixtures/vulnerable` is the
deliberately broken fixture and not a gap to close. Apart from it, `/operator`
is missing from both lists, and `/ml/serve`, `/ml/tracking` and `/ml/train` are
missing from the Docker list.

Dependabot's own options reference sets the limits. That page lists `helm`,
`terraform` and `opentofu` as package ecosystems. It lists no Kustomize or Argo
CD ecosystem, so Dependabot has no ecosystem for those two. It also applies a
default cooldown of 3 days to version updates, even when none is configured,
and not to security updates ([Dependabot options reference][dependabot-ref]).

Step 38 runs the same files with no cooldown. This run removes the cooldown on
purpose, for comparison. The lab makes the copy with a
`jq` filter that removes `minimumReleaseAge` from the top level and from every
rule. Then it runs Renovate again and counts the held updates:

```bash
cp "$ren/cfg/nocooldown.json" "$ren/repo/renovate.json"
renovate_img renovate --platform=local --report-type=file --report-path=/out/nocooldown.json >"$ren/out/nocooldown.log" 2>&1; echo "renovate exit=$?"
for r in policy nocooldown; do echo "$r: $(updates "$ren/out/$r.json" | wc -l | tr -d ' ') dependencies with an update, $(updates "$ren/out/$r.json" | grep -c '(held)') held"; done
held_policy=$(updates "$ren/out/policy.json" | grep -c '(held)'); held_none=$(updates "$ren/out/nocooldown.json" | grep -c '(held)')
[ "$held_policy" -gt "$held_none" ]
```

<!-- gate: output -->
```
renovate exit=0
policy: 24 dependencies with an update, 12 held
nocooldown: 24 dependencies with an update, 0 held
```

The same 24 dependencies have an update either way. With the policy, the
cooldown holds 12 of them. With no cooldown, none are held. The last line of
the step is a test: it fails if the policy holds no more updates than the run
without it, so the step proves the cooldown does something.

The auto-merge rule is validated here and not exercised. Local mode makes no
branches, so no pull request opens and nothing merges. The rule is only as
safe as the checks a merge waits for, so tie anything that merges unattended
to the required checks of the pipeline in
[07.03](../07-delivery/03-cicd-pipeline.md). Never tie an automerge to cluster
state. Anything that changes what a cluster runs goes through the reviewed
sync path in [07.04](../07-delivery/04-gitops-argocd.md), and the Helm, Argo
CD, Terraform and Kustomize rules above keep it there.

### Part 8: vetting a third-party chart before adoption

A chart from another project installs code you did not write into your
cluster. Vetting it answers three questions: who signed the archive, what
the rendered manifests run, and how the upstream project is run. The lab
uses cert-manager v1.14.0 as the example. Steps 39 to 43 cover the checks.
The lab renders and scans the chart and installs nothing, so there is no
namespace to label here. When you do install a third-party chart, label its
namespace first, at the lowest Pod Security level it works under, as the
chapters in Part 05 do.

The chart's signing key comes from the maintainers. Step 39 fetches the
keyring and checks its sha256 against the published value before the
keyring is used. Then `helm pull --verify` fetches the chart and its
`.prov` file and checks the chart against them:

```bash
cd "$work/vet" && fetch_verified "https://cert-manager.io/public-keys/$CM_KEY" "$CM_KEY_SHA" "$work/vet/$CM_KEY"
helm pull cert-manager --repo https://charts.jetstack.io --version "$CM_VERSION" --verify --keyring "$work/vet/$CM_KEY" 2>&1 | sed 's/ <.*>$//'
ls cert-manager-*
```

<!-- gate: output -->
```
sha256 3c150100c94f127dc92acbc5d71dc6417cd87b726fc542ea5e15e8f98653284c  cert-manager-keyring-2021-09-20-1020CF3C033D4F35BAE1C19E1226061C665DF13E.gpg  matches the published value
Signed by: cert-manager Maintainers
Using Key With Fingerprint: 1020CF3C033D4F35BAE1C19E1226061C665DF13E
Chart Hash Verified: sha256:1a67ca4de423e034a68fa1327fc093fdd926aa5d14b0a59d37721d1d8c3762c4
cert-manager-keyring-2021-09-20-1020CF3C033D4F35BAE1C19E1226061C665DF13E.gpg
cert-manager-v1.14.0.tgz
cert-manager-v1.14.0.tgz.prov
```

The verified line says who signed the chart and which key did it. The
Helm provenance page explains the `.prov` file and the keyring
([Helm provenance][helm-prov]). cert-manager documents the same keyring and
the `--verify` flow in its Helm install guide ([cert-manager Helm
installation][cm-helm]).

Step 40 is deliberate. It appends one byte to a copy of the chart archive
and runs `helm verify` on the copy, which must fail:

```bash
cd "$work/vet" && mkdir -p tampered && cp "cert-manager-$CM_VERSION.tgz" "cert-manager-$CM_VERSION.tgz.prov" tampered/ && printf 'x' >>"tampered/cert-manager-$CM_VERSION.tgz" && fails helm verify --keyring "$work/vet/$CM_KEY" "tampered/cert-manager-$CM_VERSION.tgz"
```

<!-- gate: output -->
```
Error: sha256 sum does not match for cert-manager-v1.14.0.tgz: "sha256:1a67ca4de423e034a68fa1327fc093fdd926aa5d14b0a59d37721d1d8c3762c4" != "sha256:d5cf0a228ed15623fbdade2a812b34ac84cb9943a80eca424f3dda4a6ed5a721"
exit=1
```

One appended byte is enough. The check compares the archive's sha256 sum
with the one in the signed provenance, so any change to the file fails.
This is the reason to verify the archive you install, not a copy of it.

Step 41 renders the chart at its default values and lists the images the
rendered manifests would run:

```bash
cd "$work/vet" && helm template cm "cert-manager-$CM_VERSION.tgz" --namespace cert-manager > rendered.yaml && grep -E '^\s+image:' rendered.yaml | sed -e 's/^ *image: *//' -e 's/"//g' | sort -u | tee images.txt
echo "images pinned by digest: $(grep -c '@sha256:' images.txt || true)"
```

<!-- gate: output -->
```
quay.io/jetstack/cert-manager-cainjector:v1.14.0
quay.io/jetstack/cert-manager-controller:v1.14.0
quay.io/jetstack/cert-manager-startupapicheck:v1.14.0
quay.io/jetstack/cert-manager-webhook:v1.14.0
images pinned by digest: 0
```

The chart runs four images from `quay.io/jetstack`, and none is pinned by
digest. The baseline in [01.01][baseline-digest] asks for digests on
third-party images from their first appearance, so an adopter pins these four
in its own values, or records an exception in the chart's adoption record with
a reason, an owner and an expiry, the habit from [05.09][ch09].

Step 42 scans the rendered manifests with Trivy's configuration scanner
and counts the findings by severity:

```bash
cd "$work/vet" && mkdir -p scan && cp rendered.yaml scan/ && trivy config --quiet --format json scan | jq -r '[.Results[]?.Misconfigurations[]?] | group_by(.Severity) | map("\(.[0].Severity): \(length)") | .[]'
```

<!-- gate: output -->
```
CRITICAL: 8
HIGH: 2
LOW: 24
MEDIUM: 7
```

At default values, the rendered chart carries 8 critical findings and 2
high ones. The severities are the scanner's own, for the render as shipped.
The lab counts the findings and does not list them, so this chapter does not
say which checks fired. An adopter reads each one, sets the chart's values
where it exposes a fix, and scans the rendered output again with those
values.

Step 43 reads the upstream project's OpenSSF Scorecard from the public
REST API. It prints the overall score, then each check that scored below
10:

```bash
curl -fsS https://api.scorecard.dev/projects/github.com/cert-manager/cert-manager | jq -r '"score \(.score) from Scorecard \(.scorecard.version)", (.checks[] | select(.score < 10) | "  \(.name): \(.score)")'
```

<!-- gate: output -->
```
score 8.5 from Scorecard v5.7.0
  Security-Policy: 9
  Packaging: -1
  CII-Best-Practices: 5
  Signed-Releases: 0
  SAST: 0
  Branch-Protection: -1
```

Signed-Releases scores 0. Scorecard's own check list rates it as a High risk,
and it is the check that asks whether releases are signed ([check
list][scorecard-checks]). That check looks for signature and provenance files
in the release assets of the GitHub repository. The chart's `.prov` file is
published on the chart repository, which is a different place, so a verified
chart and a Signed-Releases score of 0 do not contradict each other. The two
`-1` lines are checks that returned no score, and the lab prints no reason for
them, so the chapter draws no conclusion from them. The score is
pre-calculated, so it is read from the API, not measured by you. The Scorecard
README covers the API and the checks it omits from the weekly results
([README][scorecard-readme]). The API is at [api.scorecard.dev][scorecard-api].

Provenance does not equal safe config. The `.prov` check proves that the
archive is the one the maintainers signed. It says nothing about the
defaults the chart ships, and the 8 critical findings above come from
those defaults. A chart can pass the signature check and still need
changes before it runs in your cluster.

Not every project ships a `.prov` file. This was checked by hand with
`curl -I` on 2026-12-11, outside the lab transcript. The argo-helm project
publishes one for its charts, and the URL for argo-cd 7.0.0 returned HTTP 200.
The kube-prometheus-stack 60.0.0 `.prov` URL returned 404. Check each chart
with `curl -I` on its `.prov` URL before you plan a verified install. A chart
with no `.prov` file gets the other checks, and the gap goes in its adoption
record.

A production note in [07.01](../07-delivery/01-packaging-helm.md) says to sign
the charts you publish with `helm package --sign`. This section is the consumer
side of that: what to check before a chart you did not publish is installed.

Every adopted chart gets an adoption record, kept beside the chart's
values. The lab's record for cert-manager v1.14.0 looks like this:

| Field | Value from the lab |
|---|---|
| Chart | cert-manager v1.14.0, from `charts.jetstack.io` |
| Provenance | `.prov` present; keyring sha256 matched; `Chart Hash Verified` |
| Image digests | 0 of 4 images pinned by digest |
| Scorecard | 8.5 with Scorecard v5.7.0, read 2026-12-10 |
| Scan | Trivy config, default values: CRITICAL 8, HIGH 2, MEDIUM 7, LOW 24 |

A record that does not list the scan or the digests is not a vetting
record. Update the record when the chart version changes, and run the
checks again on the new archive, not on the old one.

Part 9 is cleanup. Step 44 stops the lab server, and the script's exit handler
removes the temporary directory.


### What did not work the first time

The lab ran 5 of the 6 runner runs it was allowed. Runs 2, 3 and 5 succeeded,
and run 5 is the recorded transcript. These came up on the way, and each one
changed the lab.

1. A first local run showed npm 11 not running the postinstall script, because
   the fixture's package metadata lacked `hasInstallScript`. The fixture now
   carries it.
2. The payload first leaked the name of an environment variable from the
   machine that ran it. It now reads only `LAB_FAKE_` variables.
3. [Run 1][run-1] passed, but its transcript failed the evidence gate, because
   `name@1.2.3` reads as an email address. The script now writes the `@` of a
   tool's output as ` @`, and keeps `name@version` out of the commands it
   prints. That is why the transcript shows `@p18-05-lab/leftpad @1.0.0`.
4. [Run 3][run-3] printed nothing for step 32. [Run 4][run-4] showed why: npm 11
   reported a corrupted tarball (`zlib: incorrect header check`, exit 253) and
   not `EINTEGRITY`, because the step had appended bytes to the tarball and
   left it unreadable. The step now repacks a valid tarball with changed
   content, and the lab fails unless the install reports `EINTEGRITY`.
5. The first version of the Dependabot comparison (step 37) read the wrong
   field of `dependabot.yml` with `awk`. It was fixed, and step 37 first ran on
   runner run 3 and passed on run 5.
6. `npm install-scripts approve` for the lab package wrote a name-only entry
   and warned that its lockfile entry lacks something (the lab cuts the
   message, so the cause is not captured). For `esbuild` from the public
   registry it wrote a pinned entry (step 23).
7. The Scorecard CLI needs a token that the generic job does not pass, so the
   lab reads the REST API.
8. Part 7 was not run on the development machine, because it had no reachable
   container engine. The runner exercised it for the first time, so no local
   run of Part 7 backs the transcript.

## Cited, not run

Some claims in this chapter rest on sources the lab did not run. Each item
below names its source. Read the source before you rely on the claim.

- **Dependabot on the Bookstore.** Not run. The
  [Dependabot options reference][dependabot-ref] lists the settings.
  Dependabot applies a default cooldown of 3 days to version updates, even
  when you configure no cooldown. It does not apply it to security updates.
  Its ecosystem list has helm, terraform and opentofu, and no Kustomize or Argo
  CD entry. The lab's Renovate run reads kustomize and argocd files as well
  (lab steps 35 and 36).
- **Scorecard CLI on an upstream.** Not run. The CLI needs a token. The
  [Scorecard v5.7.0 README][scorecard-readme] names `GITHUB_AUTH_TOKEN` and
  accepts `GITHUB_TOKEN`, `GH_AUTH_TOKEN` or `GH_TOKEN` in its place. Lab step
  43 read a pre-calculated score from the public REST API instead. The
  [check list][scorecard-checks] rates Pinned-Dependencies at Medium risk, and
  Signed-Releases and Maintained at High.
- **Renovate opening and merging a real pull request.** Not run. Local mode
  creates no branches, so it cannot open a pull request, and the auto-merge
  rule is validated but not exercised. The [local platform page][renovate-local]
  marks that platform as experimental.
- **Reproducing xz-utils and Shai-Hulud.** Not run. Read the primary reports.
  Andres Freund's post to oss-security of 29 March 2024 describes the xz
  backdoor in the distributed tarballs ([oss-security][oss-xz]). The NVD entry
  for [CVE-2024-3094][nvd-xz] scores it 10.0 under CVSS 3.1. The
  [CISA alert on xz-utils][cisa-xz] covers the same event. For the npm worm,
  read the [CISA alert of 23 September 2025][cisa-npm] and the
  [Unit 42 analysis][unit42].
- **Measuring a model's hallucination rate, or a real slopsquatted package.**
  Not run. The source is [arXiv 2406.10279][arxiv] by Spracklen et al. It
  studied 16 models and 576,000 code samples. It reports a hallucinated-package
  rate of at least 5.2% for commercial models and 21.7% for open-source ones.
  The lab checks package names, not models, so it measures no model's rate, and
  it registers no invented name.
- **Terraform provider lock file checksums.** Not run. Terraform records
  provider checksums in `.terraform.lock.hcl`, and it refuses a provider
  package that matches none of them. The [dependency lock file page][tf-lock]
  describes this as trust on first use.
- **A gatekeeper proxy answering 403.** Not run. A Go module proxy can act as a
  gatekeeper. It answers 403 for modules that are not on an approved list. The
  [Go modules reference][go-proxy] gives the protocol. Lab step 15 used a
  proxy that served altered bytes, which is a different failure.
- **An owned npm scope, and a scoped registry setting.** Not run. npm's advice
  is to own your private scope on the public registry, so nobody else can
  publish a package with the same name ([npm config][npm-config]). The lab's
  npm steps use one registry.
- **Signature checks on third-party images.** Not run. Checking a registry
  image's signature with cosign is the subject of
  [05.03](../05-security/03-supply-chain.md), and this chapter's vetting step
  covers a chart's provenance and the images' digests only.
- **A hand-written pinned `allowScripts` entry for the lab package.** Not run.
  It was tried once in a local test that is not in the transcript, so the
  chapter makes no claim about it.
- **The OpenSSF malicious-packages feed, beyond the OSV queries.** Not run. The
  lab queried OSV (step 21) and got `MAL-` ids back for two of the cases. The
  [malicious-packages repository][ossf-mal] holds reports in OSV format.
  Reading or syncing the whole feed is outside this lab.
- **Checks made by hand on 2026-12-11.** The `.prov` URLs for argo-cd 7.0.0
  (HTTP 200) and kube-prometheus-stack 60.0.0 (HTTP 404) were fetched with
  `curl -I`, and are not in the transcript.

## How it works under the hood

### Pip version choice across indexes

pip searches every index it is given, with no priority between them. It
collects matches from all of them and picks the best one by version number.
A higher version on a public index beats a lower version on a private index
that has the same name. This is dependency confusion. The pip docs call
`--extra-index-url` unsafe for private names for this reason.

Lab steps 8 and 9 set up the case. The internal index has 1.2.0 of a package,
and the public index has a 99.0.0 with the same name. Step 9 installs with
both indexes listed. Step 10 is the fix: one index, the internal one, which
serves the approved public packages itself.

### Hash checking in pip

A `--hash` on any requirement turns on hash-checking mode for the whole
install. The mode is all or nothing. Every requirement and every dependency
then needs a hash and an exact `==` pin. `--require-hashes` forces the mode
on. Lab step 28 prints the hash to pin. Step 29 shows pip refusing a file
whose bytes no longer match the hash in the requirements file. Step 30 tests
a requirement that has no hash under that flag.

### go.sum, the checksum database and the mirror

Each `h1:` line in `go.sum` is a hash of a module's content. When the go
command meets a hash it has not recorded, it checks that hash against the
checksum database. It skips the check only where GOPRIVATE or GONOSUMDB
matches the module. The database is a global list of these hashes. It is
built on a transparent log, a Merkle tree backed by Trillian, so every client
reads the same log.

That is why a mirror cannot alter bytes without notice. If a proxy serves
different bytes for a version, the hash no longer matches the one in the
database, and the go command stops with a security error. Lab step 15 shows
this. A proxy serves different bytes for the same version, and
`go mod tidy` stops with a security error that names the checksum server's
hash. Step 14 edits a `go.sum` line by hand and gets the same class of error
from `go build`.

`go mod verify` is a different check, and it does not read `go.sum`. It
hashes each module in the module cache and compares the result with the hash
it recorded when that module was first downloaded. Step 13 changes a file in
the module cache. `go mod verify` then reports that the directory has been
modified, and it exits with status 1.

The checksum database proves that everyone gets the same bytes. It does not
prove that the bytes are safe. The `github.com/boltdb-go/bolt` case from
Typosquatting shows the gap: the mirror kept serving a backdoored version after
the Git tag was rewritten. A hash check says the bytes match a record. It does
not say the bytes are safe. A mirror cannot change the bytes unnoticed, but it
can keep serving bytes that the original no longer has.

### npm lockfile integrity and install scripts

`package-lock.json` stores an integrity value for each tarball, a sha512 value
(step 31 prints one). The registry publishes npm 12.2.2 itself with a sha512
value and no sha256, which is why step 2 checks it that way. `npm ci` checks
each tarball against its integrity value before it unpacks the tarball. Lab
step 32 changes a tarball on the registry and runs `npm ci` again. The install
stops with EINTEGRITY, and no `node_modules` directory is left behind.

The lockfile also records which packages have an install script, in the field
`hasInstallScript`. Lab step 19 reads that field with jq. Lab step 18 installs
with npm 11.20.0, which still runs such scripts and warns about the ones that
no allow list covers. npm 12 changes the default. It skips `preinstall`,
`install` and `postinstall` for any dependency with no matching `allowScripts`
entry, and it ends with a list of what it skipped. Lab step 22 shows the same
install with npm 12. The script does not run, and the file it would have
written is absent.

### Renovate local-mode report and pending checks

`renovate --platform=local` runs in the current directory. Its dry run
defaults to `lookup`, and any other dry-run value falls back to `lookup`. It
creates no branches. With `reportType` set to file and a `reportPath` given,
it writes a JSON report. Lab step 35 runs local mode on the example files with
the policy and lists what each manager found. Lab step 36 lists the updates.
In that list, `(held)` marks a release that is younger than the cooldown
allows.

A release still inside its `minimumReleaseAge` window gets a pending status
check until the age passes. The docs recommend `internalChecksFilter` set to
`strict`, which is also the default. It filters out pending releases, and it
skips a pull request unless a version that is not pending exists, so a release
inside its window gets no branch or pull request until it ages. Only with
`internalChecksFilter` set to `none` or `flexible` and `automerge` also set does
Renovate open the pull request at once and merge it after the age has passed,
with a `renovate/stability-days` status check while it waits. Local mode opens
no pull requests, so the lab shows neither.

### Why a cooldown helps, and what it cannot do

A cooldown is a delay between a release and its first use. A release that is
pulled or flagged in its first days never reaches a build that waits. Renovate
calls this a dependency cooldown, and it applies the window per version. Its
default `minimumReleaseAgeBehaviour` is timestamp-required, so a release with
no timestamp is not treated as stable.

The npm form is `min-release-age`, in days. Lab step 24 installs a package
that was published seconds earlier with `--min-release-age=7`. npm 12 reports
no versions available for it, and the install does not happen.

A cooldown cannot do these things:

- It does not check that a release is safe. A malicious release that stays
  published past the window passes.
- It does not look at what a release does at install time. The script block
  in lab step 22 covers that case, and the cooldown does not.
- It holds version updates only. Dependabot's default cooldown leaves
  security updates alone, so a security path has to exist.
- With npm, if the window blocks `npm audit fix`, npm keeps the vulnerable
  version and exits non-zero. A cooldown with no exit plan keeps a known flaw
  in place.
- It does nothing for a version that was installed before the window was set.

## Production notes

> **In production:** Run one private registry that proxies only the public
> packages your team has approved. Point every build at that registry and at
> no other index. Artifactory and Nexus are two products that can fill this
> role. They are named as examples only, and the lab does not run either.

> **In production:** Set GOPRIVATE and GONOSUMDB in CI, not only on laptops.
> The go command checks a module against the checksum database unless one of
> these settings matches it. A runner without the settings checks differently
> from a laptop that has them. Put both settings in the pipeline's
> environment.

> **In production:** Install with `npm ci --ignore-scripts`. Review each
> `allowScripts` entry in code review, the same way you review a new
> dependency. `npm install-scripts ls` lists what the install would run, so
> attach its output to the review. With `--ignore-scripts` nothing runs on
> install, so an approved script needs an explicit `npm rebuild <package>`
> step, as in lab step 23.

> **In production:** Run Renovate as the hosted app or as a scheduled job in
> CI. The local platform is experimental and creates no branches, so use it
> for dry runs such as lab steps 35 and 36, and not as the production updater.

> **In production:** Set a cooldown in each package manager and in Renovate.
> Keep an emergency path for security updates, and write it down. Name who may
> release a held security update and how. Without the path, a window that
> blocks a fix keeps the vulnerable version in place.

> **In production:** Plan a Shai-Hulud style drill. When an incident names
> packages, sweep every lockfile and SBOM for those names and versions, using
> the SBOM and scanning work in
> [Part 05 ch.03](../05-security/03-supply-chain.md). Then rotate the
> credentials the malicious code could read: npm tokens, GitHub personal
> access tokens and cloud API keys. Re-scanning what is already built and
> published is the subject of
> [18.04](04-vulnerability-management-at-scale.md).

> **In production:** Make the registry check a required status check on every
> pull request that adds a dependency. Lab step 26 runs the depvet check on
> each added name, for its first release and its release count. A pull
> request should not merge while that check is red.

> **In production:** Verify a Helm chart against its provenance file before it
> reaches a cluster. cert-manager and argo-helm publish `.prov` files for their
> charts. The `kube-prometheus-stack` 60.0.0 `.prov` URL returned 404 when
> checked on 2026-12-11. A chart with no provenance file needs another control,
> such as a pinned digest and a review of the chart source.

> **In production:** Keep the exception record for each held or pinned
> dependency. It should name the package, the reason, the owner and an expiry
> date. The review habit around such records is in [Part 05 ch.09][ch09].

## Quick Reference

Secure forms only. Each line is the form to use, not the one to avoid.

```bash
# Go: keep private modules out of the public proxy and checksum database
go env -w 'GOPRIVATE=example.com/acme/*'
go env -w 'GONOSUMDB=example.com/acme/*'
# Go: verify the module cache against the hashes recorded at download
go mod verify
# Python: every requirement pinned by version and hash, from one index
pip install --require-hashes --index-url INTERNAL -r requirements.txt
# npm: install from the lockfile with install scripts off
npm ci --ignore-scripts
# npm: review the scripts that packages declare
npm install-scripts ls
# npm: hold releases younger than seven days
npm install --min-release-age=7
# Helm: verify a chart against its provenance file before use
helm pull CHART --repo URL --version V --verify --keyring FILE
# Renovate: fail if the configuration needs a migration
renovate-config-validator --strict
```

Policy skeleton for each repository, kept beside the lockfiles:

```text
Dependency policy: <repository or system>
Owner: <team that answers for it>
Index: <the one internal index, and the public packages it proxies>
Pinning: lockfiles, go.sum and requirements files with hashes
Scripts: install-time scripts off by default; allow list reviewed
         in code review
Cooldown: <days> for routine updates; emergency path for security
          updates
Exceptions: package, reason, owner, expiry date; reviewed when it lapses
Review: the registry check is a required status check on pull requests
Incident: sweep lockfiles and SBOMs for the named packages, then rotate
          credentials
```

Checklist before a dependency change merges:

1. Every install comes from the one approved index, with versions and
   hashes pinned.
2. Verification runs in CI, with GOPRIVATE and GONOSUMDB set there too.
3. Install scripts are off, and each allowed script was reviewed in the
   pull request.
4. The new release has aged past the cooldown, or it has a security reason
   and the emergency path.
5. The registry check is a required status check, and the exception record
   has an expiry date.


## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **A clean `npm audit` and a clean `trivy fs` ran on the package from
   Part 4. Why do they say nothing about it?**
    <details><summary>Show answer</summary>

    Both tools match the package's name and version against a list of
    advisories. A package that no advisory names matches nothing, so the scan
    comes back clean. The list learns about a malicious package only after
    someone reports it, and every case this chapter relies on shows that lag.
    The xz backdoor was public on 2024-03-29 ([CVE-2024-3094][nvd-xz]), and one
    part of it lived only in the distributed tarballs, not in git
    ([oss-security post][oss-xz]). The Go typosquat `github.com/boltdb-go/bolt`
    was uploaded in November 2021, and the Go vulnerability database catalogued
    it as [GO-2025-3451][go-2025-3451] on 2025-02-05. Shai-Hulud compromised
    over 500 npm packages before [CISA's alert][cisa-npm] of 2025-09-23
    described it.

    A clean result means "no advisory yet". It does not mean the package is
    clean. Judge a new package by what it does when installed and by what its
    source changed, and keep the scanner for the advisories it actually has.

    </details>

2. **pip installed 99.0.0 from the public index, although your internal index
   holds 1.2.0 of the same name. What decides that, and which two settings
   remove the choice?**
    <details><summary>Show answer</summary>

    pip searches every index you give it, with no priority between them. It
    then takes the best match by version number, so 99.0.0 from the public index
    beats 1.2.0 from the internal one. pip's own documentation calls
    `--extra-index-url` unsafe for packages that are not in the main repository,
    because an attacker can publish a public package with the same name, and
    that one may be chosen instead of the private package
    ([pip install][pip-install]).

    Either of two settings removes the choice:

    - **One index.** Point pip at the internal index only and drop the public
      one. An internal index that mirrors approved public packages gives pip
      nothing else to pick from.
    - **A pin with `==` and a hash.** Hash-checking mode installs only a file
      whose hash matches the one you recorded, so a 99.0.0 from any index is
      refused. Hash checking is all or nothing: every requirement and every
      dependency needs a hash and an `==` pin. See
      [secure installs][pip-secure].

    </details>

3. **A proxy served different bytes for a module version that Go had not seen
   before. Go refused them. You set `GOSUMDB=off`, and Go accepted them. What
   was lost, and what did `go.sum` record?**
    <details><summary>Show answer</summary>

    With the checksum database on, Go checks the hash of a module that has no
    line in `go.sum` against `sum.golang.org`. That database is a shared,
    append-only log, so every client sees the same hash for a version. The
    altered bytes did not match it, so Go refused them.

    With `GOSUMDB=off`, Go accepts the hash without checking it anywhere. What
    was lost is the independent check that these bytes are the ones everybody
    else received. Nothing else in the chain replaces it. Setting `GOPRIVATE`
    or `GONOSUMDB` for a path turns the same check off for that path, so look
    at those too
    ([checksum database post][go-mirror] and
    [modules reference][go-auth]).

    `go.sum` recorded the hash of the bytes that were accepted, which were the
    altered ones. From then on the file guards the altered copy, not the
    release. A later fetch of the real release fails the `go.sum` check, and Go
    reports that as a security error and deletes the file.

    </details>

4. **Renovate held 12 of its 24 updates. What does held mean, and why keep
   Helm, Argo CD and Terraform off auto-merge?**
    <details><summary>Show answer</summary>

    Held means the release is younger than the minimum release age in the
    policy. Renovate waits for it. The update is not dropped. It becomes
    eligible when the release is old enough
    ([minimum release age][renovate-age]).

    The policy sets `internalChecksFilter` to `strict`, so a held release gets
    no branch and no pull request until it has aged, and Renovate shows it on
    the dependency dashboard. Only with `none` or `flexible` and `automerge`
    does Renovate open the pull request at once and merge it after the age has
    passed, with a `renovate/stability-days` status check
    ([configuration options][renovate-config]). Under either setting the age
    is a gate on time, not on content. A chart, provider or Argo CD setting
    that is malicious and older than the window passes it.

    Those three managers change what runs with cluster or cloud rights. Renovate
    reads Helm chart dependencies, has no default file patterns for Argo CD, so
    you set your own, and reads Terraform providers and modules. Terraform keeps
    provider checksums in `.terraform.lock.hcl` and refuses a package that
    matches none of them. A person should read the diff before that file
    changes, so these updates stay in review.

    </details>

5. **An agent's pull request adds a package name that PyPI does not have. A
   second adds a real package whose first release was published yesterday.
   What does the registry check say, and what does it not say?**
    <details><summary>Show answer</summary>

    For the first name, the check says that no package by that name exists on
    the index. Models invent package names often enough to matter. Spracklen et
    al. measured hallucinated-package rates of at least 5.2% for commercial
    models and 21.7% for open-source ones, across 576,000 code samples and
    205,474 unique names
    ([arXiv 2406.10279][arxiv]).
    The check does not say the name is safe to create. A name that is free today
    can be registered tomorrow, by someone who saw the same invented name in a
    model's output. Treat a missing name as a bug in the change, and remove it.

    For the second name, the check says the package exists, when its first
    release was, and how many releases it has. It does not say the package is
    benign, that it is the package the author meant, or that its maintainers
    are who they say. A package a day old with a few releases is the usual shape
    of a typosquat or a confusion attack. The age and count are signals to
    weigh, not a verdict. The fields come from the registry: the upload time of
    each release on PyPI, `time.created` in the npm packument, and the `Time`
    field in the Go proxy's `.info` file.

    </details>

6. **`helm verify` passed for cert-manager, yet Trivy reports CRITICAL findings
   on the rendered manifests. Are the two results in conflict?**
    <details><summary>Show answer</summary>

    No. They answer different questions. `helm verify` checks the chart archive
    against its `.prov` file and a keyring, so it shows who published those
    bytes and that they have not changed since. cert-manager publishes a
    provenance file for its charts and documents the keyring
    ([Helm provenance][helm-prov], [cert-manager Helm install][cm-helm]).

    Trivy reads something else: what the chart configures once it is rendered,
    such as privileges, capabilities and the images that will run. A correctly
    signed chart can configure a risky setting, and the signature says nothing
    about that. The reverse holds too. A clean scan says nothing about who
    published the chart. Use provenance to establish origin and the scan to
    judge configuration. Neither replaces the other.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.15, "Software Supply Chain".**
  Building, scanning, signing and admitting images as a production pipeline,
  the same book that [05.03](../05-security/03-supply-chain.md) cites. It is
  about images, and this chapter is about the packages that go into them.
- **Go modules reference.** How `go.sum`, `GOPROXY`, `GOSUMDB`, `GOPRIVATE` and
  `go mod verify` fit together: [go.dev/ref/mod][go-ref].
- **The Go checksum database.** Why every client sees the same hash for a
  version, and what the module mirror caches: [the launch post][go-mirror].
- **pip, secure installs.** Hash-checking mode and its all-or-nothing rule:
  [pip documentation][pip-secure].
- **npm 12 install-scripts reference.** What `npm install` now skips by default
  and how `allowScripts` changes that: [npm documentation][npm-scripts].
- **GitHub changelog on the npm 12 breaking changes.** The defaults that moved
  and the versions that warn about them: [changelog entry][gh-npm12].
- **Renovate, minimum release age.** The cooldown and its pending check:
  [key concepts][renovate-age].
- **Renovate, configuration options.** `minimumReleaseAge`, `automerge` and the
  stability-days status check, with the rest of the options:
  [configuration options][renovate-config].
- **Dependabot options reference.** The cooldown options and the ecosystems
  each one supports: [options reference][dependabot-ref].
- **OpenSSF Scorecard.** What the score is and which checks the weekly results
  leave out: [README][scorecard-readme]. Pinned-Dependencies, Signed-Releases
  and Maintained, with their risk levels: [checks][scorecard-checks].
- **Helm provenance.** How `helm verify` and `helm install --verify` use a
  `.prov` file and a keyring: [Helm documentation][helm-prov].
- **Spracklen et al., "We Have a Package for You!" (USENIX Security 2025).**
  The measurement behind the hallucinated-package rates: [arXiv][arxiv].
- **oss-security, Andres Freund on xz (29 March 2024).** The upstream tarballs
  that carried the backdoor: [the post][oss-xz].
- **CISA alert on Shai-Hulud (2025-09-23).** The npm worm that used stolen
  tokens to republish packages: [the alert][cisa-npm].

[arxiv]: https://arxiv.org/abs/2406.10279
[baseline-digest]: ../01-core-workloads/01-pods.md#baseline-image-digest
[birsan]: https://medium.com/@alex.birsan/dependency-confusion-4a5d60fec610
[bleeping]: https://www.bleepingcomputer.com/news/security/researcher-hacks-microsoft-apple-more-in-novel-supply-chain-attack/
[ch09]: ../05-security/09-running-security-on-a-platform-team.md
[cisa-npm]: https://www.cisa.gov/news-events/alerts/2025/09/23/widespread-supply-chain-compromise-impacting-npm-ecosystem
[cisa-xz]: https://www.cisa.gov/news-events/alerts/2024/03/29/reported-supply-chain-compromise-affecting-xz-utils-data-compression-library-cve-2024-3094
[cm-helm]: https://cert-manager.io/docs/installation/helm/
[dependabot-ref]: https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference
[gh-npm12]: https://github.blog/changelog/2026-06-24-upcoming-breaking-changes-for-npm-v12/
[go-2025-3451]: https://vuln.go.dev/ID/GO-2025-3451.json
[go-auth]: https://go.dev/ref/mod#authenticating
[go-mirror]: https://go.dev/blog/module-mirror-launch
[go-private]: https://go.dev/ref/mod#private-modules
[go-proxy]: https://go.dev/ref/mod#goproxy-protocol
[go-ref]: https://go.dev/ref/mod
[go-verify]: https://go.dev/ref/mod#go-mod-verify
[helm-prov]: https://helm.sh/docs/topics/provenance/
[npm-config]: https://docs.npmjs.com/cli/v11/using-npm/config
[npm-scripts]: https://docs.npmjs.com/cli/v12/commands/npm-install-scripts
[nvd-xz]: https://services.nvd.nist.gov/rest/json/cves/2.0?cveId=CVE-2024-3094
[oss-xz]: https://www.openwall.com/lists/oss-security/2024/03/29/4
[ossf-mal]: https://github.com/ossf/malicious-packages
[pip-install]: https://pip.pypa.io/en/stable/cli/pip_install/
[pip-secure]: https://pip.pypa.io/en/stable/topics/secure-installs/
[renovate-age]: https://docs.renovatebot.com/key-concepts/minimum-release-age/
[renovate-config]: https://docs.renovatebot.com/configuration-options/
[renovate-local]: https://docs.renovatebot.com/modules/platform/local/
[run-1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48643704962
[run-3]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48647893000
[run-4]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48648861370
[run-main]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48650747789
[scorecard-api]: https://api.scorecard.dev
[scorecard-checks]: https://raw.githubusercontent.com/ossf/scorecard/v5.7.0/docs/checks.md
[scorecard-readme]: https://raw.githubusercontent.com/ossf/scorecard/v5.7.0/README.md
[socket-bolt]: https://socket.dev/blog/malicious-package-exploits-go-module-proxy-caching-for-persistence
[tf-lock]: https://developer.hashicorp.com/terraform/language/files/dependency-lock
[transcript]: ../examples/security-lab/evidence/18-05.txt
[unit42]: https://unit42.paloaltonetworks.com/npm-supply-chain-attack/
