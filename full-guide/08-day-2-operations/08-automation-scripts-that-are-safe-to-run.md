# Automation scripts that are safe to run

> The small scripts operators write every week, made safe to run twice: bash
> that stops where it should and does nothing under `--dry-run`, Python
> clients that page, retry and apply with a field manager, a cloud sweep
> tested offline, and a CronJob cleaner whose Role allows two verbs on one
> resource in labelled namespaces only.

**Estimated time:** about 45 min read, about 15 min hands-on (the lab is
scripted and took 3 minutes on a runner)

**Lab tier:** A (kind). Part A needs no cluster. Part B uses a kind cluster
that you own, with a context that starts with `kind-`. Run it only against
clusters you own.

**Prerequisites:**

- [01.07](../01-core-workloads/07-jobs-and-cronjobs.md): Jobs, CronJobs and TTL
- [05.01](../05-security/01-authn-authz-rbac.md): RBAC
- [05.02](../05-security/02-pod-security.md): the baseline's fields
- [02.06](../02-networking/06-network-policies.md): default-deny NetworkPolicy
- [00.04][ref-04]:
  pages and `continue` tokens
- [00.06](../00-foundations/06-declarative-api-model.md#server-side-apply-run):
  server-side apply
- [11.14][ref-03]:
  the hash-pinned `kubernetes` client install and the Go 409 retry

**You'll know after this:**

- say which cases `set -e` does not stop, and show each one
- fix a script's shellcheck findings, and say what each code protects against
- write a `--dry-run` that every destructive step honours, and a bats test
  that fails when one does not
- page a list with `limit` and `continue`, retry a 429 and a 409 correctly,
  and apply with a field manager
- say why a 409 from apply is a conflict and not a stale read
- test Kubernetes and cloud code with the API faked at the client boundary,
  and say what a fake cannot show
- give a CronJob a Role that allows exactly `list` and `delete` on Jobs in
  labelled namespaces, and check it with `kubectl auth can-i`
- say why a dry run can delete

<!-- tags: bash, python, shellcheck, bats, pytest, boto3, moto, kubernetes-client, server-side-apply, rbac, cronjob, dry-run, automation -->

## Why this exists

Operators write the same small scripts every week. One prunes old objects, one
cleans up finished Jobs, one tags a bucket, one applies a ConfigMap. Each
starts as a few lines typed at a terminal. Then it moves into cron, into CI or
into a Pod, and it runs under an identity with a token. Its reach grows, and
nobody decides that it should.

A script like this has more reach than its author thinks. A cleaner written
for one namespace can see every namespace its token allows. A delete meant for
the Job it just listed can hit a Job of the same name that was created a second
later. A run that fails halfway can leave the next run to repair a state that
nobody wrote down.

These scripts also fail where a schedule does not notice. A person at a
terminal sees the error scroll past. A cron job writes it to a log that nobody
reads, unless the script exits non-zero and something looks at the Job.

Ownership is split. Go and client-go belong to
[11.02](../11-advanced-production-patterns/02-operator-development.md) (its Go
extension) and to [11.14][ref-03].
Alert-driven remediation belongs to
[15.11](../15-day-to-day-production-ops/11-day-to-day-production-ops.md). This
chapter owns the weekly bash and Python, and running one in the cluster with
the least privilege it needs.

For Jobs you own, [01.07](../01-core-workloads/07-jobs-and-cronjobs.md) has the
right answer: `ttlSecondsAfterFinished` lets the Job controller delete a
finished Job and its Pods. The cleaner in this chapter is for Jobs you do not
own, which you cannot give a TTL. The pattern is the point.

## Mental model

A safe script has four properties. Each one is tested, not assumed.

1. **It stops on the errors that matter.** Strict mode does most of the work,
   and it has holes you need to know by name. Part A lists nine of them.
2. **It is safe to run twice.** It checks before it changes, so a rerun finds
   nothing left to do.
3. **Every destructive step goes through one gate, and `--dry-run` closes
   it.** A bats test fails if a step skips the gate.
4. **It has the least reach the platform can give.** A Role, a label selector,
   a UID precondition and a dedicated ServiceAccount.

The tests here fake the API at the client boundary, so the logic runs with no
cluster. A fake shows your logic, not the server's behaviour. Where the two
disagree, the server is right. The lab's one real finding about this came from
a real API server, not from a fake: a dry run placed in the wrong part of a
request deleted the Jobs it was meant to protect. The fix is in the request
body, and Part B shows why.

## Threats and controls

The threats below are specific to scripts that change state.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| The script continues after a failed step | Strict mode, a `trap` on EXIT, and a check on each step's status. The holes in `set -e` are listed and tested | [GNU bash manual, The Set Builtin](https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html) |
| An unquoted variable expands to something else (SC2086, SC2115) | Quote every expansion. Write `"${var:?}"` before a path is removed | [SC2086](https://www.shellcheck.net/wiki/SC2086), [SC2115](https://www.shellcheck.net/wiki/SC2115) |
| A rerun repeats the damage | Check before change. Write to a temporary name, then `mv` into place | Part A, below |
| A dry run that is not dry | One `act` gate in front of every destructive step. A bats test that fails when a step skips it. `dryRun` in the DeleteOptions body | [API concepts: dry-run](https://kubernetes.io/docs/reference/using-api/api-concepts/#dry-run) |
| A cleaner that can delete anywhere | A Role per labelled namespace, no `get` and no Pod verbs, checked with `kubectl auth can-i` | [05.01](../05-security/01-authn-authz-rbac.md) |
| A delete that hits a recreated object | `preconditions.uid` in the DeleteOptions body. A mismatch answers 409 Conflict and deletes nothing | [DeleteOptions](https://kubernetes.io/docs/reference/kubernetes-api/common-definitions/delete-options/) |
| Deleted Jobs leave their Pods | `propagationPolicy: Background` in the same body | [Garbage collection](https://kubernetes.io/docs/concepts/architecture/garbage-collection/#background-cascading-deletion) |
| A retry storm against a throttled API | Honour `Retry-After`. Capped exponential backoff with jitter. Retry only the statuses you name | [API Priority and Fairness](https://kubernetes.io/docs/concepts/cluster-administration/flow-control/) |
| A download or package that is not what you pinned | A SHA-256 taken from the release asset. A check that the bats tag peels to the pinned commit. `pip install --require-hashes`. Image digests | [05.03](../05-security/03-supply-chain.md), [11.14](../11-advanced-production-patterns/14-controller-engineering-and-testing.md) |
| The script's own token does more than it needs | A dedicated ServiceAccount with only the verbs it uses. `automountServiceAccountToken` set on purpose | [05.01](../05-security/01-authn-authz-rbac.md) |

Not covered: a malicious script author, who can write around any control, and
cloud IAM design, which is a subject of its own.

## Diagrams

### Diagram A: where each script runs and what it may touch (Mermaid)

Three places, three levels of reach. The lab runs in the first two. The third
is drawn so you can see what the lab does not reach.

```mermaid
flowchart LR
  subgraph machine["Your machine or CI"]
    sc["shellcheck"]
    bt["bats"]
    py["pytest"]
    mo["moto, in process"]
  end
  subgraph kind["kind cluster"]
    cj["CronJob: job-cleaner"] --> job["Job"] --> pod["Pod: clean_jobs.py"]
    pod --> api["API server"]
    api -->|"Role allows list and delete on Jobs"| a["namespace p08-08-a"]
    api -->|"Role allows list and delete on Jobs"| b["namespace p08-08-b"]
    api -.->|"403 Forbidden: no binding"| o["namespace p08-08-other"]
  end
  subgraph cloud["Cloud, not reached by the lab"]
    s3["S3 sweep, moto here, AWS in production"]
  end
  style cloud stroke-dasharray: 4 4
  style s3 stroke-dasharray: 4 4
```

The machine lane needs no cluster. The cluster lane has one identity, the
cleaner's ServiceAccount, and the API server decides for each namespace
whether that identity may act. The dotted cloud box is the sweep from Part A.
Moto serves its API inside the test process, so nothing reaches an account.

## Hands-on: scripts that are safe to run

**Run it with its script.** The lab header has the commands that start it. The
other blocks show what [labs/08-08.sh](../examples/security-lab/labs/08-08.sh)
runs, so do not paste them as they stand.

This section runs the scripts from the chapter and checks each one before you
trust it. One lab script runs it all, in two parts.

- **Part A needs no cluster.** It covers bash, Python against the Kubernetes
  API with the API faked, and a cloud sweep against moto. A linter reads the
  scripts, test suites run them, and a set of small cases shows where `set -e`
  does not stop a script. Steps 1 to 12.
- **Part B needs a kind cluster.** It runs the cleaner as a CronJob under a
  Role that allows two verbs, shows what the server refuses, and applies a
  ConfigMap with server-side apply from Python. Steps 13 to 31.

Some steps are deliberate failures, and each is labelled in its heading.

Each output block below is copied from the recorded run. The lab checks the
blocks against its transcript, so a block that does not match fails the build.

### Lab header

- **Tier.** A. Part A needs no cluster. Part B uses a kind cluster, and the
  script refuses any `kubectl` context that does not start with `kind-`.
- **Versions.**
  - shellcheck v0.12.0
  - bats-core v1.14.0
  - Python 3.14.4
  - kubernetes 37.0.3, boto3 and botocore 1.45.5, moto 5.2.7, pytest 9.2.0
  - kind v0.33.0
  - Kubernetes v1.37.0 for the node image, kubectl v1.37.2
  - `python:3.12-slim` and `busybox:1.36`, each pinned by its index digest.
    Step 16 shows the second in full, and step 15 says which Python digest the
    run used
- **Where it ran.** A GitHub-hosted runner with Ubuntu 26.04.1 LTS, 4 vCPU,
  about 16 GiB of memory and Docker 29.4.2. The recorded run is
  GitHub Actions run 50894016467, and its transcript header says
  "Runner recording, attempt 1". The recorded transcript is the runner's
  alone. The script pins shellcheck for four platforms, macOS included, and
  `PART=A` runs Part A with no cluster. It also ran to the end on an
  Apple-silicon Mac with Python 3.14 from Homebrew, but that run is not
  recorded here. The Mac's own Python 3.9 could not install the pinned
  packages, so Part A needs a recent Python.
- **How to run.** From the root of the repository:

  ```bash
  bash full-guide/examples/security-lab/labs/08-08.sh
  ```

  The script needs `docker`, `kubectl`, `kind`, `git`, `curl`, `tar`, `xz`,
  `python3` and `jq`, and it stops with a message when one is missing. It
  refuses a remote Docker engine, which is any `DOCKER_HOST` that is not a
  `unix://` socket or a Docker context that points at a remote engine. It also
  refuses a `kubectl` context that is not a kind cluster, and it does so after
  Part A has run. To run Part A alone, set `PART=A`:

  ```bash
  PART=A bash full-guide/examples/security-lab/labs/08-08.sh
  ```

  It then needs only `git`, `curl`, `tar`, `xz` and `python3`, checks neither
  Docker nor `kubectl`, and ends with exit 0 after step 12.
- **Checks that stop the script.** The shellcheck archive must match its
  published SHA-256. The bats checkout must be the pinned commit. `pip`
  installs only files that match their hashes (`--require-hashes`). The two
  images are named by digest, so an image with other contents does not pull.
  `kind load` must leave the cleaner image in the node, or the script stops
  at step 15. Each check shown in the steps below has a silent guard: when it
  passes, it prints only what the step shows.
- **What did not work the first time.** The list is at the end of Part B.
- **Measured.** The node container's memory peaked at 652 MiB over 28 samples,
  four seconds apart. The run took 174 seconds.
- **Cleanup.** On exit the script removes its scratch directory. When it has
  a cluster, it also deletes the four `p08-08-*` namespaces, the ClusterRole
  and ClusterRoleBinding it created, and the cleaner image from the host Docker
  engine. The copy that `kind load` put into the node's containerd stays until
  you delete the cluster.
- **Files.** The lab is `full-guide/examples/security-lab/labs/08-08.sh`, and
  its transcript is `full-guide/examples/security-lab/evidence/08-08.txt`. The
  scripts are in `full-guide/examples/ops-scripts/bash/`: `archive-poor.sh`,
  `archive-old.sh`, `pitfalls.sh` and `test/archive-old.bats`. The Python
  requirements are in
  `full-guide/examples/ops-scripts/python/requirements.txt`.

### Part A: bash that is safe to run twice

Part A needs no cluster. Steps 1 to 3 install the tools, and steps 4 to 9 use
them. Run them in order.

#### Step 1: shellcheck, at a pinned release

shellcheck v0.12.0 publishes no checksum file. GitHub does publish a SHA-256
for each release asset, in the `digest` field of the release API. The lab
compares the downloaded archive with that digest before it unpacks the file.
It pins four platforms:

| Asset | SHA-256 |
|---|---|
| `linux.x86_64` | `28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754` |
| `linux.aarch64` | `ce1d8583a588c1065afc6808ee2d80746d463228323281e625300b3c5df35491` |
| `darwin.aarch64` | `4ea9ce683eb2a3350fb87940161b0c2c15e5d98dff3f410860401c9c9664c11a` |
| `darwin.x86_64` | `31b90f7479ff233e612e5a30b8120bd16194bc7453e9dfdbec40328ad791850a` |

The [v0.12.0 release page][l01]
has the assets, and the
[v0.12.0 release API][l02]
has the digests. The check and the version print are these two commands. The
lab sets `SC_SHA` and `SC_FILE` before the first one runs.

```bash
echo "$SC_SHA  $SC_FILE" > dl/sha256.txt && (cd dl && { sha256sum -c sha256.txt 2>/dev/null || shasum -a 256 -c sha256.txt; })
```

<!-- gate: output -->

```
shellcheck-v0.12.0.linux.x86_64.tar.xz: OK
```

```bash
shellcheck --version | sed -n 1,2p
```

<!-- gate: output -->

```
ShellCheck - shell script analysis tool
version: 0.12.0
```

#### Step 2: bats-core, at a pinned commit

bats-core publishes no release assets. The lab clones the `v1.14.0` tag, which
is annotated, and stops unless `HEAD` is commit
`eb7f42f8d608ac693d7a4b67474f6714ea68cfc5`, the commit the tag points to. The
[v1.14.0 release page][l03]
describes the release.

Apple Git can print `refs/tags/v1.14.0 ... is not a commit!` while it clones
the annotated tag. The commit check below is what decides.

```bash
git -C bats-src rev-parse HEAD
```

<!-- gate: output -->

```
eb7f42f8d608ac693d7a4b67474f6714ea68cfc5
```

```bash
bats --version
```

<!-- gate: output -->

```
Bats 1.14.0
```

#### Step 3: the Python packages, from hashes

The Python packages come from a lock file, `requirements.txt`, that was
generated with `uv pip compile --generate-hashes`. Each entry carries the hash
of its file. `pip install --require-hashes` refuses any file that does not
match, so a changed package stops the install. The approach is the one
[chapter 11.14][ref-03]
uses for its Python client.

```bash
python3 --version && ./venv/bin/pip install --quiet --disable-pip-version-check --require-hashes -r "$OPS/python/requirements.txt" && ./venv/bin/pip list 2>/dev/null | grep -E '^(kubernetes|boto3|moto|pytest) '
```

<!-- gate: output -->

```
Python 3.14.4
boto3              1.45.5
kubernetes         37.0.3
moto               5.2.7
pytest             9.2.0
```

#### Step 4: nine cases of set -e

`pitfalls.sh` runs nine small cases. Each one runs in a fresh `bash -c` with
`set -eo pipefail`, and prints the exit status and what the case printed. The
whole script is short:

```bash
#!/usr/bin/env bash
# shellcheck disable=SC2016  # the single quotes are intended: bash -c expands them
# Where set -e does not stop a script. Each case runs in a fresh bash with
# errexit and pipefail set, and prints the exit status and what it printed.
# Used by the 08.08 lab.

try() { # NAME CODE
  local out rc
  out=$(bash -c "set -eo pipefail; $2" 2>&1); rc=$?
  out=${out//$'\n'/ }
  printf '%-34s exit=%s printed=%s\n' "$1" "$rc" "${out:-nothing}"
}

try 'a function called plainly'    'f() { false; echo went-on; }; f'
try 'the same call, in an if'      'f() { false; echo went-on; }; if f; then echo passed; fi'
try 'false in an && list'          'false && echo x; echo went-on'
try 'first stage of a pipeline'    'false | cat; echo went-on'
try 'the same, without pipefail'   'set +o pipefail; false | cat; echo went-on'
try 'substitution in an argument'  'echo "[$(false)]"; echo went-on'
try 'substitution in an assignment' 'v=$(false); echo went-on'
try 'local v=$(false)'             'f() { local v=$(false); echo went-on; }; f'
try 'local v; v=$(false)'          'f() { local v; v=$(false); echo went-on; }; f'
```

Run it.

```bash
bash "$OPS/bash/pitfalls.sh"
```

<!-- gate: output -->

```
a function called plainly          exit=1 printed=nothing
the same call, in an if            exit=0 printed=went-on passed
false in an && list                exit=0 printed=went-on
first stage of a pipeline          exit=1 printed=nothing
the same, without pipefail         exit=0 printed=went-on
substitution in an argument        exit=0 printed=[] went-on
substitution in an assignment      exit=1 printed=nothing
local v=$(false)                   exit=0 printed=went-on
local v; v=$(false)                exit=1 printed=nothing
```

The rule behind each row is in the
[Set Builtin][set]
section of the GNU bash manual.

| Case | Exit | Why |
|---|---|---|
| A function called plainly | 1 | `set -e` stops at the failing command |
| The same call, in an `if` | 0 | A command in an `if` test does not trigger it |
| `false` in an `&&` list | 0 | Only the last command of an `&&` list is checked |
| First stage of a pipeline | 1 | With pipefail, a failed stage fails the pipeline |
| The same, without pipefail | 0 | The status is that of the last stage |
| Substitution in an argument | 0 | The status of `$(...)` is lost to the command it is an argument of |
| Substitution in an assignment | 1 | A bare assignment takes the status of its substitution |
| `local v=$(false)` | 0 | `local` succeeds, which hides the failure |
| `local v; v=$(false)` | 1 | Declared first, the assignment fails and stops the script |

The fix for the `local` row is to declare and assign on separate lines.
shellcheck reports the one-line form as SC2155.

`shopt -s inherit_errexit` makes command substitution inherit `set -e`. The
[Shopt Builtin][shopt]
section describes it. The lab did not run with it, so the table shows the
default.

Writing `pitfalls.sh` showed a pitfall of its own. The first version ran each
case in a subshell joined with `||`, and that is itself a place where `-e` is
ignored, so it showed the pitfall in every row and not the case. Each case now
runs in its own `bash -c`, which starts with `-e` on.

#### Step 5: word splitting

Most of the findings in step 6 come from one behaviour. An unquoted variable
is split on spaces and expanded as a glob.

```bash
f="old file.log"; printf '[%s]' $f; echo; printf '[%s]' "$f"; echo
```

<!-- gate: output -->

```
[old][file.log]
[old file.log]
```

The first `printf` got two words, so a file with a space in its name becomes
two arguments. The quoted form gets one. shellcheck reports the unquoted form
as [SC2086](https://www.shellcheck.net/wiki/SC2086).

#### Step 6: shellcheck on the poor script

`archive-poor.sh` does the same job as `archive-old.sh`, and it is written
badly on purpose. Read it first. It has no strict mode, no quoting, no dry run
and no cleanup on failure.

```bash
#!/bin/bash
# DELIBERATELY POOR: the script the chapter runs shellcheck on. Do not use it.
# It gzips *.log files older than DAYS from SRC into DEST, then removes them.

SRC=$1
DEST=$2
DAYS=$3
TMP=/tmp/archive-work

count_files() {
  local n=$(ls $1 | wc -l)
  echo $n
}

cd $SRC
mkdir -p $DEST $TMP

count=0
for f in `ls $SRC | grep '\.log$'`; do
  if [ -n "`find $SRC/$f -mtime +$DAYS`" ]; then
    gzip -c $SRC/$f > $TMP/$f.gz
    mv $TMP/$f.gz $DEST/$f.gz
    rm $SRC/$f
    count=$((count + 1))
  fi
done

echo "archived $count files, $(count_files $DEST) in $DEST"
rm -rf $TMP/*
```

shellcheck reports 24 findings in it, with 7 distinct codes.

```bash
cd "$OPS/bash" && shellcheck -f gcc archive-poor.sh
```

<!-- gate: output -->

```
archive-poor.sh:11:9: warning: Declare and assign separately to avoid masking return values. [SC2155]
archive-poor.sh:11:13: note: Use find instead of ls to better handle non-alphanumeric filenames. [SC2012]
archive-poor.sh:11:16: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:12:8: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:15:1: warning: Use 'cd ... || exit' or 'cd ... || return' in case cd fails. [SC2164]
archive-poor.sh:15:4: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:16:10: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:19:10: note: Use $(...) notation instead of legacy backticks `...`. [SC2006]
archive-poor.sh:19:11: warning: Don't use ls | grep. Use a glob or a for loop with a condition to allow non-alphanumeric filenames. [SC2010]
archive-poor.sh:19:14: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:20:12: note: Use $(...) notation instead of legacy backticks `...`. [SC2006]
archive-poor.sh:20:18: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:20:23: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:20:34: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:21:13: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:21:18: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:21:28: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:22:13: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:22:19: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:22:25: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:23:8: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:23:13: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:28:44: note: Double quote to prevent globbing and word splitting. [SC2086]
archive-poor.sh:29:8: warning: Use "${var:?}" to ensure this never expands to /* . [SC2115]
```

Count the codes with the same output piped through `grep`, `sort` and `uniq`:

```bash
cd "$OPS/bash" && shellcheck -f gcc archive-poor.sh | grep -o 'SC[0-9]*' | sort | uniq -c | sort -rn
```

<!-- gate: output -->

```
     17 SC2086
      2 SC2006
      1 SC2164
      1 SC2155
      1 SC2115
      1 SC2012
      1 SC2010
```

#### Step 7: the same job after the fixes

`archive-old.sh` is the fixed version. It is the script you would run. Read it
in full. The parts to notice are the strict mode and argument checks at the
top, the `act` gate that every destructive step passes through, the scratch
directory made with `mktemp -d` next to the archives, the traps, the write to
a temporary name followed by `mv`, and the idempotence check.

The idempotence check has a limit. The script skips an archive only when
`cmp` says the archived content equals the file. When `DEST` already holds
an archive of that name with different content, the script does not archive
over it. It prints `conflict: NAME`, leaves the original in `SRC`, and exits
1 after the summary line. Without that branch, the `mv` would replace the
earlier archive, and the `rm` would then delete the only other copy of its
content. A conflict is a case for you to resolve: rename one of the files
and run again.

```bash
#!/usr/bin/env bash
# Archive *.log files older than DAYS from SRC into DEST as gzip files, then
# remove each original. Safe to run twice: a file already archived with the same
# content is only removed from SRC, and an archive is written under a temporary
# name and renamed into place. A file whose name is already archived with
# different content is a conflict: it is left in SRC, the archive is not
# touched, and the script exits 1 at the end. --dry-run prints every step and
# changes nothing.
#
#   archive-old.sh [--dry-run] SRC DEST DAYS
set -euo pipefail

usage() { echo "usage: ${0##*/} [--dry-run] SRC DEST DAYS" >&2; exit 2; }

dry_run=0
if [[ ${1:-} == --dry-run ]]; then dry_run=1; shift; fi
(( $# == 3 )) || usage
src=$1 dest=$2 days=$3
[[ -d $src ]] || { echo "no such directory: $src" >&2; exit 2; }
[[ $days =~ ^[0-9]+$ ]] || { echo "DAYS must be a whole number: $days" >&2; exit 2; }

# Every destructive step goes through act, so --dry-run covers all of them.
act() {
  if (( dry_run )); then printf 'dry-run: %s\n' "$*"; else "$@"; fi
}

# The scratch directory sits next to the archives, so the final mv stays on one
# filesystem and is atomic. The traps remove it on success, error and signal.
# Bash runs a signal's trap when the command in progress finishes.
work=
cleanup() { [[ -z $work ]] || rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

archive_one() { # FILE TARGET: gzip into the scratch directory, then rename into place
  gzip -c -- "$1" > "$work/${1##*/}.gz"
  mv -- "$work/${1##*/}.gz" "$2"
}

act mkdir -p -- "$dest"
(( dry_run )) || work=$(mktemp -d -- "$dest/.work.XXXXXX")

archived=0 removed=0 conflicts=0
while IFS= read -r -d '' file; do
  name=${file##*/}
  target=$dest/$name.gz
  if [[ -f $target ]]; then
    if gzip -dc -- "$target" | cmp -s -- - "$file"; then
      echo "already archived: $name"
    else
      echo "conflict: $name"
      conflicts=$((conflicts + 1))
      continue
    fi
  else
    echo "archiving: $name"
    act archive_one "$file" "$target"
    archived=$((archived + 1))
  fi
  act rm -- "$file"
  removed=$((removed + 1))
done < <(find "$src" -maxdepth 1 -type f -name '*.log' -mtime "+$days" -print0)

kept=$(find "$src" -maxdepth 1 -type f -name '*.log' | wc -l)
echo "archived=$archived removed=$removed kept=$kept dry_run=$dry_run"
if (( conflicts )); then
  echo "$conflicts file(s) share a name with an archive of different content; left in $src" >&2
  exit 1
fi
```

The script leaves out `cd` altogether. It passes full paths, so there is no
directory change to check, and the `cd` finding in step 6 has nothing to
guard. Every expansion is quoted, and the listing uses `find` with `-print0`
rather than `ls`.

shellcheck passes both files:

```bash
cd "$OPS/bash" && shellcheck archive-old.sh pitfalls.sh; echo "shellcheck exit=$?"
```

<!-- gate: output -->

```
shellcheck exit=0
```

`pitfalls.sh` has one directive, and it is the only one in the set:

```bash
# shellcheck disable=SC2016  # the single quotes are intended: bash -c expands them
```

SC2016 warns about single quotes that hold a `$`. In `pitfalls.sh` the quotes
are the point: the string goes to `bash -c`, which expands it in the child
shell. The directive is narrow, so the rest of the file is still checked.

Each of the seven codes is a fix in `archive-old.sh`:

| Code | Count | What breaks | Fix in `archive-old.sh` |
|---|---|---|---|
| [SC2086](https://www.shellcheck.net/wiki/SC2086) | 17 | An unquoted `$var` splits on spaces and globs | Quote every expansion |
| [SC2006](https://www.shellcheck.net/wiki/SC2006) | 2 | Backticks hide quoting and nest badly | Use `$(...)` |
| [SC2164](https://www.shellcheck.net/wiki/SC2164) | 1 | A failed `cd` leaves the script in the wrong directory | No `cd`; full paths |
| [SC2155](https://www.shellcheck.net/wiki/SC2155) | 1 | `local x=$(cmd)` hides the status of `cmd` | Declare, then assign |
| [SC2115](https://www.shellcheck.net/wiki/SC2115) | 1 | `rm -rf "$var/"*` runs as `/*` when `$var` is empty | `rm -rf -- "$work"`, only when `$work` is set |
| [SC2012](https://www.shellcheck.net/wiki/SC2012) | 1 | `ls` output breaks on unusual file names | `find -print0` and `read -d ''` |
| [SC2010](https://www.shellcheck.net/wiki/SC2010) | 1 | `ls \| grep` breaks on unusual file names | `find -name` |

#### Step 8: the bats tests

The tests live in `examples/ops-scripts/bash/test/archive-old.bats`. Each test
builds a small tree in a scratch directory and runs the script against it.
The `setup` function makes two old logs, one of them with a space in its name,
a new log and a text file. Here is the whole file.

```bash
#!/usr/bin/env bats
# Tests for archive-old.sh. Each test gets its own temporary directories.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../archive-old.sh"
  SRC="$BATS_TEST_TMPDIR/src"
  DEST="$BATS_TEST_TMPDIR/dest"
  mkdir -p "$SRC"
  age old.log 5
  age "old with space.log" 5
  age new.log 0
  echo keep > "$SRC/notes.txt"
}

# contains TEXT: fail the test unless the output of the last run has TEXT. The
# [[ ]] form does not fail a test on old bash versions, so this uses grep.
contains() { grep -qF -- "$1" <<<"$output"; }

# age FILE DAYS: create FILE in SRC with a modification time DAYS days ago.
age() {
  echo "content of $1" > "$SRC/$1"
  if (( $2 > 0 )); then
    touch -d "$2 days ago" "$SRC/$1" 2>/dev/null || touch -t "$(date -v-"$2"d +%Y%m%d%H%M)" "$SRC/$1"
  fi
}

@test "old logs are archived and removed, new logs and other files stay" {
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  [ -f "$DEST/old.log.gz" ]
  [ -f "$DEST/old with space.log.gz" ]
  [ ! -e "$SRC/old.log" ]
  [ -e "$SRC/new.log" ]
  [ -e "$SRC/notes.txt" ]
  [ "$(gzip -dc "$DEST/old.log.gz")" = "content of old.log" ]
}

@test "a second run changes nothing" {
  "$SCRIPT" "$SRC" "$DEST" 2
  before=$(find "$SRC" "$DEST" -type f | sort | xargs ls -l | awk '{print $5, $NF}')
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "archived=0 removed=0"
  after=$(find "$SRC" "$DEST" -type f | sort | xargs ls -l | awk '{print $5, $NF}')
  [ "$before" = "$after" ]
}

@test "a run that stopped after archiving finishes by removing the original" {
  mkdir -p "$DEST"
  gzip -c "$SRC/old.log" > "$DEST/old.log.gz"
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "already archived: old.log"
  [ ! -e "$SRC/old.log" ]
}

@test "--dry-run prints each step and changes nothing" {
  run "$SCRIPT" --dry-run "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "dry-run: rm -- $SRC/old.log"
  contains "dry_run=1"
  [ -e "$SRC/old.log" ]
  [ ! -e "$DEST" ]
}

@test "a failing gzip leaves no scratch directory and does not remove the original" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/gzip"
  chmod +x "$BATS_TEST_TMPDIR/bin/gzip"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -ne 0 ]
  [ -e "$SRC/old.log" ]
  [ -z "$(find "$DEST" -name '.work.*')" ]
}

@test "bad arguments are refused with status 2" {
  run "$SCRIPT" "$SRC" "$DEST" soon
  [ "$status" -eq 2 ]
  run "$SCRIPT" "$SRC"
  [ "$status" -eq 2 ]
  run "$SCRIPT" "$BATS_TEST_TMPDIR/missing" "$DEST" 2
  [ "$status" -eq 2 ]
}

@test "a file whose name is already archived with other content is kept, not archived over" {
  mkdir -p "$DEST"
  echo "an earlier file with this name" | gzip -c > "$DEST/old.log.gz"
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 1 ]
  contains "conflict: old.log"
  [ -e "$SRC/old.log" ]
  [ "$(gzip -dc "$DEST/old.log.gz")" = "an earlier file with this name" ]
  [ ! -e "$SRC/old with space.log" ]
}

@test "a TERM during gzip exits 143 and leaves no scratch directory" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nsleep 2\n' > "$BATS_TEST_TMPDIR/bin/gzip"
  chmod +x "$BATS_TEST_TMPDIR/bin/gzip"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$SCRIPT" "$SRC" "$DEST" 2 >/dev/null 2>&1 3>&- &
  pid=$!
  sleep 1
  kill -TERM "$pid"
  status=0
  wait "$pid" || status=$?
  [ "$status" -eq 143 ]
  [ -e "$SRC/old.log" ]
  [ -z "$(find "$DEST" -name '.work.*')" ]
}
```

```bash
bats "$OPS/bash/test"
```

<!-- gate: output -->

```
1..8
ok 1 old logs are archived and removed, new logs and other files stay
ok 2 a second run changes nothing
ok 3 a run that stopped after archiving finishes by removing the original
ok 4 --dry-run prints each step and changes nothing
ok 5 a failing gzip leaves no scratch directory and does not remove the original
ok 6 bad arguments are refused with status 2
ok 7 a file whose name is already archived with other content is kept, not archived over
ok 8 a TERM during gzip exits 143 and leaves no scratch directory
```

The eight tests cover the behaviour the header promises:

1. Old logs are archived and removed, and new logs and other files stay.
2. A second run changes nothing.
3. A run that stopped after archiving finishes by removing the original.
4. `--dry-run` prints each step and changes nothing.
5. A failing `gzip` leaves no scratch directory and does not remove the
   original. A PATH shim stands in for `gzip` and makes it fail.
6. Bad arguments are refused with status 2.
7. A file whose name is already archived with other content is a conflict.
   The script exits 1, the original stays in `SRC`, and the earlier archive
   is read back unchanged.
8. A `TERM` during `gzip` exits 143 and leaves no scratch directory. A shim
   stands in for `gzip` and sleeps for two seconds, and the test sends `TERM`
   after one. Bash runs a trap after the command in progress finishes, so the
   exit happens when the shim returns. A terminal's Ctrl-C reaches `gzip` too,
   because it goes to the whole foreground process group.

The `contains` helper near the top of the file checks the output of a run. It
uses `grep` on purpose. On bash 3.2, the shell macOS ships, a failing
`[[ ... ]]` that is not the last command of a test did not fail the test. That
was observed on a Mac. `grep` returns a status the test does see.

#### Step 9 (deliberate): a destructive step that skips the gate

This step is deliberate. It copies the script to `bug-bash/`, changes one
line so the delete no longer goes through `act`, and runs the tests on the
copy. The real script is not touched.

```bash
diff "$OPS/bash/archive-old.sh" bug-bash/archive-old.sh; bats bug-bash/test 2>&1 | grep -E '^(not ok|ok|#)' | head -11
```

<!-- gate: output -->

```
61c61
<   act rm -- "$file"
---
>   rm -- "$file"
ok 1 old logs are archived and removed, new logs and other files stay
ok 2 a second run changes nothing
ok 3 a run that stopped after archiving finishes by removing the original
not ok 4 --dry-run prints each step and changes nothing
# (from function `contains' in file bug-bash/test/archive-old.bats, line 17,
#  in test file bug-bash/test/archive-old.bats, line 60)
#   `contains "dry-run: rm -- $SRC/old.log"' failed
ok 5 a failing gzip leaves no scratch directory and does not remove the original
ok 6 bad arguments are refused with status 2
ok 7 a file whose name is already archived with other content is kept, not archived over
ok 8 a TERM during gzip exits 143 and leaves no scratch directory
```

The bare `rm` ignores `--dry-run`, so it deletes the file even when the run
was meant to change nothing. Test 4 catches it. The test looks for the
`dry-run: rm` line in the output, and that line is no longer printed. The
other seven tests pass, so a test suite that only checks the real run would
not have seen the bug.

### Part A: Python and the Kubernetes API

Part A is the Python half of this chapter's scripts. It covers the patterns a
script needs when it lists many objects, waits out a busy API server, and
writes a field that other tools also write. The helpers sit in one file, and
their tests run with no cluster and no network.

The client is the official `kubernetes` package, version 37.0.3. Its README
lists Kubernetes 1.37 as fully supported
([README][ref-01]),
and the lab's node runs Kubernetes v1.37.0. Version 37.0.0 moved the client to
a generated form that validates the arguments of each call with Pydantic
([CHANGELOG][ref-02]).
The package needs Python 3.10 or later.

Two details of the client matter for the helpers. An `ApiException` has
`.status`, `.reason`, `.headers` and `.body`, and since 37.0.0 `.body` is
decoded text. A server-side apply call is a `patch_namespaced_*` method with a
different content type, and it needs a field manager name.

The packages are pinned with hashes, the same way as in
[11.14][ref-03]. Step 3 installed them, and it installs them only if every
file matches its hash. In the commands below, `$OPS` is the
`examples/ops-scripts` directory of the guide's repository.

#### The helpers: kube_ops.py

`kube_ops.py` has five public names: `paginate`, `call_with_retry`,
`update_with_retry`, `apply` and `FieldConflict`. None of them takes a client
object. Each one takes the client call itself, such as
`batch.list_namespaced_job`, and calls it with the arguments it needs. A test
passes a fake call in its place, and the helper runs the same code either way.

The file imports only the standard library and the client's exception class.
It has no mutable global state, and it knows nothing about Jobs or ConfigMaps.
The cleaner and the ConfigMap script both import it.

```python
"""Small, reusable helpers for scripts that talk to the Kubernetes API with the
official Python client: paged lists, retries on 429 and 409, and server-side
apply with a field manager. Nothing here knows about Jobs or ConfigMaps.

Every function takes the client call as an argument, so a test can pass a fake
and no cluster is needed. 08.08 explains each helper.
"""
import json
import random
import time

from kubernetes.client.exceptions import ApiException

APPLY_PATCH = "application/apply-patch+yaml"


class FieldConflict(Exception):
    """A server-side apply was refused because another manager owns a field."""

    def __init__(self, causes):
        self.causes = causes
        super().__init__("; ".join(causes) or "field conflict")


def retry_after_seconds(exc, default):
    """The Retry-After header of a 429, in seconds, or the default."""
    value = (exc.headers or {}).get("Retry-After")
    try:
        return max(0.0, float(value))
    except (TypeError, ValueError):
        return default


def call_with_retry(fn, *args, attempts=6, base=0.5, cap=20.0, retry_statuses=(429,),
                    sleep=time.sleep, jitter=random.random, **kwargs):
    """Call fn(*args, **kwargs). On a status in retry_statuses wait and try again.

    The wait honours the server's Retry-After header, and otherwise doubles from
    base up to cap, with jitter so many clients do not retry in step. After the
    last attempt the ApiException is raised unchanged. Other errors are raised
    at once: a 403 or a 404 will not change by waiting.
    """
    for attempt in range(1, attempts + 1):
        try:
            return fn(*args, **kwargs)
        except ApiException as exc:
            if exc.status not in retry_statuses or attempt == attempts:
                raise
            delay = min(cap, base * 2 ** (attempt - 1))
            wait = retry_after_seconds(exc, delay * (0.5 + jitter() / 2))
            sleep(min(wait, cap))


def paginate(list_fn, *args, limit=200, **kwargs):
    """Yield every item of a list call, one page of `limit` at a time.

    The loop follows the continue token, never the item count: a page may hold
    fewer than `limit` items, even none, and still have a next page. A 410 Gone
    means the token expired mid-list; the list then restarts once from the
    beginning, and items already yielded (by UID) are not yielded again.
    """
    seen, restarts, token = set(), 0, None
    while True:
        try:
            page = call_with_retry(list_fn, *args, limit=limit, _continue=token, **kwargs)
        except ApiException as exc:
            if exc.status == 410 and restarts < 1:
                restarts, token = restarts + 1, None
                continue
            raise
        for item in page.items:
            uid = item.metadata.uid
            if uid in seen:
                continue
            seen.add(uid)
            yield item
        token = page.metadata._continue
        if not token:
            return


def update_with_retry(read, mutate, write, attempts=5, **retry):
    """Read-modify-write that survives 409 Conflict.

    A 409 on a write means the object changed since it was read. Waiting does
    not fix that; reading again does. So each attempt reads, applies `mutate` to
    the fresh object, and writes it back.
    """
    for attempt in range(1, attempts + 1):
        obj = call_with_retry(read, **retry)
        mutate(obj)
        try:
            return call_with_retry(write, obj, **retry)
        except ApiException as exc:
            if exc.status != 409 or attempt == attempts:
                raise


def apply(patch_fn, name, namespace, body, field_manager, force=False, dry_run=False, **retry):
    """Server-side apply of `body` as `field_manager`.

    patch_fn is a typed patch call such as CoreV1Api.patch_namespaced_config_map.
    A 409 here is a field conflict, not a stale read: retrying the same request
    gets the same answer, so it raises FieldConflict with the server's message
    for each field and manager. force=True takes those fields over.
    """
    try:
        return call_with_retry(
            patch_fn, name, namespace, body,
            field_manager=field_manager, force=force or None,
            dry_run="All" if dry_run else None,
            _content_type=APPLY_PATCH, **retry)
    except ApiException as exc:
        if exc.status != 409:
            raise
        try:
            causes = [f'{c.get("field", "")}: {c.get("message", "")}'.strip(": ")
                      for c in json.loads(exc.body)["details"]["causes"]]
        except (TypeError, ValueError, KeyError):
            causes = [str(exc.reason)]
        raise FieldConflict(causes) from exc
```

##### Pages that follow the token

`paginate` follows the continue token. It never counts items. A page can hold
fewer items than `limit`, or none at all, and still have a next page. The
client's own docstring for the `limit` argument of `list_namespaced_job` says
the same thing, so the loop asks one question: is the token empty? When it is,
the list is done.

The mechanism is explained in
[00.04, Pages and continue tokens][ref-04],
and this section does not repeat it. The API's own description of chunking is
in
[API concepts: retrieving large results sets in chunks][ref-05].

A continue token expires. By default it lasts about 5 minutes, and after
that the server answers 410 Gone. `paginate` restarts the list once
from the beginning, and it skips every UID it has already yielded, so no item
comes out twice. A second 410 is raised. A list that keeps expiring fails with
an error and does not loop forever.

Each page call goes through `call_with_retry`, so a 429 on one page is waited
out and the list carries on.

##### Retries: 429 waits, 409 re-reads

Two status codes come back from a busy or changing API. They need different
fixes.

A 429 means the server is refusing the request for now. API Priority and
Fairness, stable since Kubernetes 1.29, can reject requests with 429
([flow control][ref-06]).
The same request can succeed later, so the helper waits and tries again. If
the response has a `Retry-After` header, the helper waits for that many
seconds, with no jitter. If it does not, the helper doubles the wait from
`base` up to `cap` and scales it by a jitter factor between 0.5 and 1, so that
many clients do not retry in step. No wait is longer than `cap`, even when the
header asks for more.

Only the statuses in `retry_statuses` are retried, and by default that is 429
alone. A 403 or a 404 is raised at once, because waiting does not change the
answer.

The tests check both paths. With a `Retry-After` of 7, the helper waits 7.0
seconds twice and then succeeds. Without the header, a `base` of 1 and a `cap`
of 4 give the waits `[1, 2, 4, 4, 4]` across six attempts, with the jitter
fixed at 1. The tests are
shown under testing at the client boundary, below.

A 409 is a different problem, and it has two meanings.

The first is a stale write. An update came back 409 because someone changed
the object between your read and your write. Waiting does not fix that, but
reading the object again does. `update_with_retry` reads the fresh copy,
applies the change to it, and writes again, up to `attempts` times. The same
rule, read the latest version and retry on 409, is covered for the Go client in
[11.14, Conflicts: read the latest version, retry on 409][ref-07].

The second is a field conflict from server-side apply. It is covered in the
next section, because `apply` does not retry it.

##### Apply: a field manager, and a 409 that is a conflict

Server-side apply merges your object into the stored one, and the server
records which manager owns each field. It has been stable since Kubernetes
1.22
([server-side apply][ref-08]).
Every apply names a field manager. `apply` sends the patch method with
`_content_type` set to `application/apply-patch+yaml` and the manager in
`field_manager`. It sends `force` only when the caller asks for it.

A 409 from an apply is a field conflict. Another manager owns a field this
request sets. Retrying the same request gets the same answer, so `apply` never
retries a 409. It raises `FieldConflict` instead. The exception holds one entry
per cause in the server's `details.causes`, each with the field and the
server's message, and the message names the other manager. The caller then
picks one of three answers:

- `force`, which takes the field over and makes this manager its only owner;
- drop the field from the request, and leave it with the other manager;
- share the field, so both managers own it.

The
[conflicts section of the server-side apply docs][ref-09]
lists these three choices. [00.06, Two managers, one field][ref-10]
shows the same conflict with kubectl.

##### Dry run belongs in the body

A dry run asks the server to run every stage except storage, with
`dryRun=All` on the request
([dry run][ref-11]).
For a patch, the dry run is a query parameter, and `apply` sends it that way.

A delete is different. A delete can carry a `DeleteOptions` body, and the
client's `V1DeleteOptions` has a `dry_run` field for it. The dry run has to go
in that body. If you pass `dry_run="All"` as a keyword next to a body, it
travels as the query parameter, and the server ignores it.

The server reads `DeleteOptions` from the body when there is a body, and it
reads the query only when the body is empty. The check is in
[delete.go at v1.37.2, lines 95 to 125][ref-12].
So a keyword `dry_run="All"` next to a body deletes the object for real. We
found this when the lab's check that a dry run deleted nothing failed on a
local cluster. Step 25 of the lab reproduces it: one call with the dry run as
the keyword deletes its Job, and one with `dry_run=["All"]` in the body keeps
its Job.

A dry run is also authorized exactly like the real request, so a dry run
finds a missing permission too
([dry-run authorization][ref-13]).

The fake in `conftest.py` reads the dry run from the body only, as the server
does. The test `test_dry_run_is_in_the_delete_body_and_logs_would_delete` pins
it. If the cleaner ever sent its dry run as the query parameter, the fake would
record a delete and the test would fail.

#### Testing at the client boundary

The tests replace the client at its edge. A fake object has the same method
names and returns the same shapes the code reads, so the helper runs as it
would against a server. Nothing opens a socket.

The fakes live in `conftest.py`:

- `api_error(status, headers, body)` builds an `ApiException` with the status,
  headers and body set.
- `page(items, token)` builds a list page with a continue token.
- `Clock` records each sleep and waits for none. Tests pass `sleep=clock.sleep`
  and a fixed `jitter` so that every wait is exact.
- `FakeBatch` lists Jobs in pages of `limit`, with real continue tokens, and
  records every delete. It reads the dry run from the body only.
- `FakeCore` lists namespaces.

```python
"""Fakes for the Kubernetes client. The tests replace the client at its edge:
a fake API object with the same method names, returning the same shapes, so
the code under test runs unchanged and no cluster is needed."""
import datetime as dt
import sys
from pathlib import Path
from types import SimpleNamespace as NS

import pytest
from kubernetes.client.exceptions import ApiException

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

NOW = dt.datetime(2026, 12, 21, 12, 0, tzinfo=dt.timezone.utc)


def api_error(status, headers=None, body=None):
    exc = ApiException(status=status, reason=f"status {status}", body=body)
    exc.headers = headers
    return exc


def page(items, token=None):
    return NS(items=items, metadata=NS(_continue=token))


def job(name, namespace="a", uid=None, done_ago=None, labels=None):
    """A Job; done_ago is how long ago it completed, or None for one still running."""
    conditions = [] if done_ago is None else [NS(type="Complete", status="True")]
    return NS(
        metadata=NS(name=name, namespace=namespace, uid=uid or f"uid-{namespace}-{name}", labels=labels,
                    creation_timestamp=NOW - dt.timedelta(days=10)),
        status=NS(conditions=conditions, completion_time=None if done_ago is None else NOW - done_ago))


class Clock:
    """A sleep that records instead of waiting."""
    def __init__(self):
        self.waits = []

    def sleep(self, seconds):
        self.waits.append(seconds)


class FakeBatch:
    """list_namespaced_job pages by `limit` over the Jobs it holds, with real
    continue tokens; delete_namespaced_job records every call."""
    def __init__(self, jobs_by_ns, deny=(), errors=None):
        self.jobs, self.deny, self.errors = jobs_by_ns, set(deny), errors or {}
        self.deleted, self.delete_calls, self.list_calls = [], [], []

    def list_namespaced_job(self, namespace, limit=None, _continue=None, **kw):
        self.list_calls.append((namespace, limit, _continue))
        if namespace in self.deny:
            raise api_error(403)
        items = self.jobs.get(namespace, [])
        start = int(_continue or 0)
        end = start + (limit or len(items))
        return page(items[start:end], str(end) if end < len(items) else None)

    def delete_namespaced_job(self, name, namespace, body=None, **kw):
        """Like the real server, read the dry run from the body only: a dry_run
        keyword (the query parameter) is ignored when a body is sent."""
        self.delete_calls.append((namespace, name, body))
        if (namespace, name) in self.errors:
            raise api_error(self.errors[(namespace, name)])
        if not (body and body.dry_run):
            self.deleted.append((namespace, name))


class FakeCore:
    def __init__(self, names):
        self.names = names

    def list_namespace(self, label_selector=None, limit=None, _continue=None, **kw):
        return page([NS(metadata=NS(name=n, uid=f"ns-{n}")) for n in self.names])


@pytest.fixture
def clock():
    return Clock()
```

`test_kube_ops.py` has nine tests. Three of them are shown in full:

```python
def test_paginate_follows_the_continue_token_not_the_item_count():
    pages = [page(items("a", "b"), "t1"), page([], "t2"), page(items("c"), None)]
    seen = []

    def list_fn(limit=None, _continue=None):
        seen.append(_continue)
        return pages.pop(0)

    assert [i.metadata.name for i in kube_ops.paginate(list_fn, limit=2)] == ["a", "b", "c"]
    assert seen == [None, "t1", "t2"]   # an empty middle page did not end the list
```

```python
def test_429_waits_for_retry_after_then_succeeds(clock):
    calls = []

    def fn():
        calls.append(1)
        if len(calls) < 3:
            raise api_error(429, headers={"Retry-After": "7"})
        return "ok"

    assert kube_ops.call_with_retry(fn, sleep=clock.sleep) == "ok"
    assert clock.waits == [7.0, 7.0]
```

```python
def test_a_409_from_apply_is_a_field_conflict_and_is_not_retried(clock):
    calls = []
    body = json.dumps({"details": {"causes": [
        {"reason": "FieldManagerConflict", "message": 'conflict with "kubectl" using v1: .data.level'}]}})

    def patch(name, namespace, body_, **kw):
        calls.append(1)
        raise api_error(409, body=body)

    with pytest.raises(kube_ops.FieldConflict) as err:
        kube_ops.apply(patch, "cm", "ns", {}, "ops-script", sleep=clock.sleep)
    assert 'conflict with "kubectl"' in str(err.value)
    assert len(calls) == 1
```

The other six are these:

| Test | What it pins |
|---|---|
| `test_paginate_restarts_once_after_410_and_does_not_repeat_items` | A 410 restarts the list once, and no item comes out twice |
| `test_paginate_gives_up_on_a_second_410` | A second 410 is raised |
| `test_429_without_a_header_backs_off_exponentially_with_a_cap` | The waits are `[1, 2, 4, 4, 4]` over six attempts |
| `test_other_errors_are_not_retried` | A 403 is raised after one call, with no wait |
| `test_a_409_on_write_rereads_before_the_next_attempt` | The second write carries the newer version |
| `test_apply_sends_the_manager_and_the_apply_content_type` | The manager, the content type and `dry_run` as `"All"` are sent, and `force` is not |

`test_clean_jobs.py` has seven tests:

| Test | What it pins |
|---|---|
| `test_parse_age` | The age parser |
| `test_only_old_completed_jobs_are_deleted_across_pages` | Only finished Jobs older than the cutoff are deleted, across pages |
| `test_an_active_job_is_never_deleted_however_old` | A running Job is never deleted, however old it is |
| `test_delete_asks_for_background_propagation_and_pins_the_uid` | The delete asks for Background propagation and pins the UID |
| `test_dry_run_is_in_the_delete_body_and_logs_would_delete` | The dry run is in the body, and the log says `would-delete` |
| `test_a_refused_namespace_is_logged_and_the_next_one_still_runs` | A refused namespace is logged, and the run goes on |
| `test_a_job_that_is_already_gone_or_was_replaced_is_not_an_error` | A Job that is gone, or replaced under the same name, is not an error |

`test_s3_sweep.py` has eight tests. The next part, the sweep, explains the
script they test.

| Test | What it pins |
|---|---|
| `test_a_listing_of_seven_objects_takes_three_pages_of_three` | Seven objects come back in pages of three |
| `test_nothing_newer_than_the_cutoff_is_touched` | Objects newer than the cutoff are left alone |
| `test_dry_run_changes_nothing` | A dry run writes nothing |
| `test_delete_removes_only_tagged_objects_under_the_prefix` | Only tagged objects under the prefix are deleted |
| `test_marking_keeps_the_tags_an_object_already_has` | Marking keeps the tags the object already has |
| `test_an_empty_prefix_is_refused` | An empty prefix is refused |
| `test_a_negative_age_is_refused` | A negative age is refused |
| `test_the_client_retries_slowdown_and_gets_the_answer` | The client retries SlowDown and returns the answer |

A fake can show what our code does with an answer. It cannot show what the
server does. The fake reads the dry run from the body because step 25 showed
that the real server does, and the test passes because of that rule. The fake
only repeats what we tell it. The lab against a real cluster is the only check
on the rule itself.

#### Step 10: pytest

Step 10 runs the whole Python suite against the fakes. It needs no cluster
and no network.

```bash
python -m pytest -q -p no:cacheprovider "$OPS/python/tests"
```

<!-- gate: output -->
```
........................                                                 [100%]
24 passed in 3.02s
```

All 24 tests pass: nine in `test_kube_ops.py`, seven in `test_clean_jobs.py`
and eight in `test_s3_sweep.py`.

#### Step 11 (deliberate): a planted bug

Step 11 plants a bug on purpose, to show that the tests catch it. The change is
one line in `finished_at`. `return None` becomes
`return job.metadata.creation_timestamp`, so a Job that is still running
counts as finished.

The fake gives every Job a creation time ten days back. So the running Job
looks old enough to delete, and the bug shows as a wrong delete. It does not
show as a crash. The diff shows the one line, and pytest runs against a copy
of the tests under `bug-py/`.

```bash
diff "$OPS/python/clean_jobs.py" bug-py/clean_jobs.py; python -m pytest -q -p no:cacheprovider bug-py/tests 2>&1 | grep -E '^(FAILED|[0-9]+ (passed|failed))' | cut -c1-110
```

<!-- gate: output -->
```
35c35
<     return None
---
>     return job.metadata.creation_timestamp
FAILED bug-py/tests/test_clean_jobs.py::test_only_old_completed_jobs_are_deleted_across_pages - AssertionError
FAILED bug-py/tests/test_clean_jobs.py::test_an_active_job_is_never_deleted_however_old - AssertionError: asse
2 failed, 22 passed in 1.92s
```

Two tests fail, and 22 pass. The two failures are the ones about old completed
Jobs across pages and about an active Job that is never deleted.

#### Where the helpers live and how to reuse them

`kube_ops.py` is at
[`examples/ops-scripts/python/kube_ops.py`][ref-14].
It is one file, with no mutable global state, and `kubernetes` is its only
dependency. Three rules hold for every caller:

- Pass the method, not the client: `paginate(batch.list_namespaced_job, "ns")`.
- Inject `sleep` and `jitter` in tests, so waits are instant and exact.
- `apply` never retries a 409. A field conflict needs a decision from the
  caller, and `FieldConflict` hands it over.

### Part A: a cloud API, offline

Part A runs the S3 sweep without an account. Everything happens in one
Python process, against a fake AWS served by moto. No cluster and no network
are needed. The lab ran on Python 3.14.4 with the packages pinned in
`examples/ops-scripts/python/requirements.txt`. The scripts live in
`examples/ops-scripts/python`, which the transcript calls `$OPS`.

#### What moto is and is not

moto 5.2.7 imitates AWS APIs. `mock_aws` works as a decorator or as a context
manager. Inside it, boto3 calls go to moto instead of AWS, and the data exists
only in that process. The data vanishes when the decorator or the context
ends ([moto getting started][moto-start], [moto FAQ][moto-faq]).

moto gives you the shape of an API: the operations, the parameters and the
fields in each answer. It does not give you AWS's behaviour. Step 12 shows
the gap. The EC2 API documents `MaxResults` and `NextToken` in
[DescribeVolumes][ec2-dv] and pages its answers. Under moto, the same call
returned all seven volumes in one page and no `NextToken`. S3's
`list_objects_v2` does page under moto, which is why the sweep is built on S3
and why its paging test uses S3 too.

A green moto test therefore says that the code calls the API correctly and
reads the answer shape it expects. It says nothing about how AWS pages a large
account, how fast AWS throttles, or whether an answer is ever short.

#### The sweep: tag first, delete second

The sweep takes a bucket, a prefix and an age in days. Without `--delete` it
tags each object older than the cutoff with `sweep=candidate`. With `--delete`
it deletes only objects that are older than the cutoff and already carry that
tag, so a person can look at the tagged set first. `--dry-run` does neither.
It lists what the step would touch.

```python
"""Sweep old objects under one prefix of one S3 bucket in two safe steps.

  without --delete   tag each object older than the cutoff sweep=candidate
  with --delete      delete only objects that are older than the cutoff AND already
                     carry that tag, so a person can look at the tagged set first
  --dry-run          do neither: list what the step would touch

  s3_sweep.py BUCKET PREFIX --older-than-days N [--delete] [--dry-run]

One JSON line per action. Lifecycle rules do this job without a script when age
alone decides; use this when a human has to look first.
"""
import argparse
import datetime as dt
import json
import sys

import boto3
from botocore.config import Config

TAG = {"Key": "sweep", "Value": "candidate"}
# Standard mode retries throttling errors such as SlowDown with exponential
# backoff. max_attempts in a Config counts retries, not the first request.
RETRIES = Config(retries={"mode": "standard", "max_attempts": 8})


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def old_objects(s3, bucket, prefix, cutoff, page_size):
    """Yield (key, last_modified) for objects older than cutoff, page by page."""
    pages = s3.get_paginator("list_objects_v2").paginate(
        Bucket=bucket, Prefix=prefix, PaginationConfig={"PageSize": page_size})
    for page in pages:
        for obj in page.get("Contents", []):
            if obj["LastModified"] < cutoff:
                yield obj["Key"], obj["LastModified"]


def tag_set(s3, bucket, key):
    return s3.get_object_tagging(Bucket=bucket, Key=key)["TagSet"]


def is_candidate(s3, bucket, key):
    return TAG in tag_set(s3, bucket, key)


def mark(s3, bucket, key, dry_run):
    # PutObjectTagging sets the whole tag set, so keep the tags the object has.
    if not dry_run:
        tags = [t for t in tag_set(s3, bucket, key) if t["Key"] != TAG["Key"]] + [TAG]
        s3.put_object_tagging(Bucket=bucket, Key=key, Tagging={"TagSet": tags})


def sweep(s3, bucket, prefix, cutoff, delete=False, dry_run=False, page_size=1000, batch=1000):
    counts = {"seen": 0, "skipped": 0, "done": 0, "failed": 0}
    doomed = []
    for key, modified in old_objects(s3, bucket, prefix, cutoff, page_size):
        counts["seen"] += 1
        if delete and not is_candidate(s3, bucket, key):
            counts["skipped"] += 1
            continue
        verb = "delete" if delete else "tag"
        log(action=("would-" if dry_run else "") + verb, bucket=bucket, key=key,
            last_modified=modified.isoformat())
        if delete:
            doomed.append(key)
        else:
            mark(s3, bucket, key, dry_run)
            counts["done"] += 0 if dry_run else 1
    if doomed and not dry_run:
        for i in range(0, len(doomed), batch):
            chunk = doomed[i:i + batch]
            resp = s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": k} for k in chunk], "Quiet": True})
            for err in resp.get("Errors", []):
                log(action="error", key=err["Key"], code=err["Code"])
            counts["failed"] += len(resp.get("Errors", []))
            counts["done"] += len(chunk) - len(resp.get("Errors", []))
    log(action="summary", dry_run=dry_run, delete=delete, **counts)
    return counts


def main(argv=None, s3=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("bucket")
    parser.add_argument("prefix")
    parser.add_argument("--older-than-days", type=float, required=True)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--page-size", type=int, default=1000)
    args = parser.parse_args(argv)
    if not args.prefix:
        parser.error("an empty prefix would sweep the whole bucket")
    if args.older_than_days < 0:
        parser.error("--older-than-days must be 0 or more")
    s3 = s3 or boto3.client("s3", config=RETRIES)
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=args.older_than_days)
    counts = sweep(s3, args.bucket, args.prefix, cutoff, args.delete, args.dry_run, args.page_size)
    return 1 if counts["failed"] else 0


if __name__ == "__main__":
    sys.exit(main())
```

Five points in the script need a word.

**Tags are written back whole.** S3's
[PutObjectTagging][s3-put-tag] "sets the supplied tag-set" on the object. The
script therefore reads the object's tags, keeps every one except its own key,
adds `sweep=candidate` and writes the full list back (`mark`, lines 49 to 53).
A test, `test_marking_keeps_the_tags_an_object_already_has`, pins this. It
puts a `team` tag on an object, runs the mark and checks that `team` survives.

**The tag check and the delete are separate calls.** The sweep reads each
object's tag while it lists, and `delete_objects` runs after the whole listing,
by key, with no ETag or `LastModified` condition. An object overwritten in
between is deleted. The window grows with the size of the bucket. The script
does not close it. A conditional delete or a lifecycle rule is the tighter
control.

**An empty prefix is refused.** An empty prefix would match the whole bucket,
so `main` stops with a parser error before it makes any call. The test
`test_an_empty_prefix_is_refused` pins it. A negative age is refused the same
way, because `-7` for `7` would make every object under the prefix old; the
test `test_a_negative_age_is_refused` pins that.

**Delete errors are counted.** `delete_objects` answers with a list of
per-key errors and does not raise for them. The script logs each one as an
`error` line, adds the count to `failed`, and exits 1 when `failed` is not
zero (line 100). The keys go in chunks of `batch`, 1000 by default.

**A lifecycle rule is the simpler tool when age alone decides.** S3 lifecycle
rules expire objects by age with no script to run. Use the sweep when a person
has to see the candidates before anything is deleted.

#### Step 12: each mode, a throttled listing, and where moto is not AWS

Step 12 runs every mode of the sweep once against the same seeded bucket. The
driver, `demo_s3.py`, is shown in full below. It creates a bucket called
`lab-sweep` with six objects under `tmp/` and two under `keep/`. It then runs
the sweep with `--older-than-days 0`, which puts the cutoff at now, so every
object counts as old. moto stamps each object with the time it was seeded, and
the sweep takes its cutoff after the seeding, so a cutoff of now is enough. The
script refuses a negative age, so a mistyped `-7` cannot sweep a whole
prefix. The
placeholder credentials on line 14 are accepted by moto. They never leave the
process.

```python
"""The lab's driver for s3_sweep.py: moto serves S3 inside this process, so there
is no account, no network and no credentials of value. Run once per mode."""
import contextlib
import io
import sys

import boto3
from botocore.awsrequest import AWSResponse
from moto import mock_aws

import s3_sweep

# moto accepts any credentials; these are placeholders and never leave the process.
SESSION = dict(aws_access_key_id="testing", aws_secret_access_key="testing", region_name="eu-west-1")


def seed(s3, bucket):
    s3.create_bucket(Bucket=bucket, CreateBucketConfiguration={"LocationConstraint": "eu-west-1"})
    for i in range(6):
        s3.put_object(Bucket=bucket, Key=f"tmp/report-{i:02d}.csv", Body=b"x")
    for i in range(2):
        s3.put_object(Bucket=bucket, Key=f"keep/report-{i:02d}.csv", Body=b"x")


def keys(s3, bucket):
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=bucket)
    return sorted(o["Key"] for p in pages for o in p.get("Contents", []))


def throttle_first(s3, times):
    """Answer the first `times` ListObjectsV2 calls with S3's 503 SlowDown."""
    left = [times]

    class Raw(io.BytesIO):
        def stream(self, *args, **kwargs):
            yield self.getvalue()

    def handler(request, **kwargs):
        if left[0] > 0:
            left[0] -= 1
            body = (b'<?xml version="1.0"?><Error><Code>SlowDown</Code>'
                    b'<Message>Please reduce your request rate.</Message></Error>')
            return AWSResponse(request.url, 503, {}, Raw(body))
        return None

    s3.meta.events.register_first("before-send.s3.ListObjectsV2", handler)


def main():
    bucket, tmp_prefix = "lab-sweep", "tmp/"
    # A cutoff of now makes every object "old": moto stamps objects when they are seeded.
    old = ["--older-than-days", "0"]
    with mock_aws():
        s3 = boto3.client("s3", config=s3_sweep.RETRIES, **SESSION)
        seed(s3, bucket)
        calls = []
        s3.meta.events.register("after-call.s3.ListObjectsV2", lambda **kw: calls.append(1))
        steps = [
            ("dry run of the tag step", [bucket, tmp_prefix, *old, "--page-size", "4", "--dry-run"], True),
            ("tag step", [bucket, tmp_prefix, *old, "--page-size", "4"], False),
            ("dry run of the delete step", [bucket, tmp_prefix, *old, "--delete", "--dry-run"], False),
            ("delete step", [bucket, tmp_prefix, *old, "--delete"], False),
        ]
        for title, argv, full in steps:
            print(f"## {title}")
            before = len(calls)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = s3_sweep.main(argv, s3=s3)
            lines = out.getvalue().splitlines()
            shown = lines if full else [lines[0], f"... {len(lines) - 2} more action lines", lines[-1]]
            print("\n".join(shown))
            print(f"exit={rc} list calls={len(calls) - before} objects now: {len(keys(s3, bucket))}")
        print("## what is left:", keys(s3, bucket)[:3], "...")
        print("## a throttled list: two SlowDown answers, then the real one")
        throttle_first(s3, 2)
        resp = s3.list_objects_v2(Bucket=bucket)
        print("keys:", resp["KeyCount"], "retry attempts:", resp["ResponseMetadata"]["RetryAttempts"])
        print("## moto is not AWS: DescribeVolumes with MaxResults=3")
        ec2 = boto3.client("ec2", **SESSION)
        for _ in range(7):
            ec2.create_volume(AvailabilityZone="eu-west-1a", Size=1)
        page = ec2.describe_volumes(MaxResults=3)
        print("volumes in the first page:", len(page["Volumes"]), "NextToken:", page.get("NextToken"))


if __name__ == "__main__":
    sys.exit(main())
```

Run the driver from the scripts directory. Install the locked packages first,
in a virtual environment. Then run it.

```bash
cd "$OPS/python" && python demo_s3.py
```

`$OPS` is `examples/ops-scripts` in the repository. The first two runs use
`--page-size 4`. The dry run lists and changes nothing. The tag step then
writes the tag to the six objects under `tmp/`.

<!-- gate: output -->
```text
## dry run of the tag step
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-00.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-01.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-02.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-03.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-04.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "would-tag", "bucket": "lab-sweep", "key": "tmp/report-05.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
{"action": "summary", "delete": false, "done": 0, "dry_run": true, "failed": 0, "seen": 6, "skipped": 0}
exit=0 list calls=2 objects now: 8
```

<!-- gate: output -->
```text
## tag step
{"action": "tag", "bucket": "lab-sweep", "key": "tmp/report-00.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
... 5 more action lines
{"action": "summary", "delete": false, "done": 6, "dry_run": false, "failed": 0, "seen": 6, "skipped": 0}
exit=0 list calls=2 objects now: 8
```

The bucket holds 8 objects before and after the tag step, because tagging
adds no object. The sweep saw the six `tmp/` objects over two list calls.

Pagination is done by a boto3 paginator with a `PageSize` (lines 33 and 34).
S3 returns up to 1,000 keys per request
([ListObjectsV2][s3-list]), so 1000 is the sweep's default page size. The
lab's six objects at a page size of four give `list calls=2`. The delete
steps use the default page size, so they list in one call.

The delete steps follow. A dry run of the delete step first, then the delete
itself.

<!-- gate: output -->
```text
## dry run of the delete step
{"action": "would-delete", "bucket": "lab-sweep", "key": "tmp/report-00.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
... 5 more action lines
{"action": "summary", "delete": true, "done": 0, "dry_run": true, "failed": 0, "seen": 6, "skipped": 0}
exit=0 list calls=1 objects now: 8
```

<!-- gate: output -->
```text
## delete step
{"action": "delete", "bucket": "lab-sweep", "key": "tmp/report-00.csv", "last_modified": "2026-12-21T20:52:33+00:00"}
... 5 more action lines
{"action": "summary", "delete": true, "done": 6, "dry_run": false, "failed": 0, "seen": 6, "skipped": 0}
exit=0 list calls=1 objects now: 2
```

The delete step removed the six tagged objects. The two under `keep/` are
outside the `tmp/` prefix, so the sweep never lists them, although the cutoff
of now makes every object old.

<!-- gate: output -->
```text
## what is left: ['keep/report-00.csv', 'keep/report-01.csv'] ...
## a throttled list: two SlowDown answers, then the real one
keys: 2 retry attempts: 2
```

The sweep sets standard mode with `max_attempts` at 8 (line 24). Standard
mode is the default. It retries `SlowDown`, `RequestLimitExceeded`,
`Throttling`, `ThrottlingException` and the 500, 502, 503 and 504 codes. It
backs off exponentially with a base of 2, to at most 20 seconds, and starts at
1 second for throttling errors ([boto3 retries][boto3-retries]). In a `Config`
object `max_attempts` counts retries, not the first request, so 8 allows one
call and up to eight retries after it.

The driver answers the first two `ListObjectsV2` calls with a `503` and a
`SlowDown` body, using a `before-send` handler (lines 30 to 46). The third
call gets the real answer. The response shows `RetryAttempts` of 2. Standard
mode is the only mode the sweep uses. The adaptive mode is marked
experimental in the same boto3 guide, and the lab did not run it.

The last part of step 12 is the moto check.

<!-- gate: output -->
```text
## moto is not AWS: DescribeVolumes with MaxResults=3
volumes in the first page: 7 NextToken: None
```

The first page holds all seven volumes and has no `NextToken`. The EC2 API
pages this call, so moto's answer is not AWS's answer. The sweep's paging
test uses S3 for that reason, and a green run of the test does not show that
the sweep copes with EC2-style paging.

### Part B: a CronJob on kind

Part B runs the cleaner as a CronJob on a kind cluster that you own. Build the
cluster as chapter [00.07](../00-foundations/07-local-cluster-setup.md) does,
from the restricted default config, so that restricted is the default for any
namespace nobody labels.

#### Step 13: four namespaces

The cleaner works in four namespaces. Each one has the three Pod Security
labels at `restricted`.

- `p08-08-ops` holds the cleaner. It has no opt-in label.
- `p08-08-a` and `p08-08-b` carry `ops.bookstore.example/job-cleaner: enabled`.
  That label is the script's selector, so the cleaner sweeps these two.
- `p08-08-other` has no label. The cleaner must not touch it.

The label chooses where the cleaner looks. The Role, built in a later step, is
the control: it decides what the cleaner may do in each labelled namespace.
Step 24 labels a namespace that the Role does not cover, and shows the
cleaner refused there.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-ops
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-a
  labels:
    ops.bookstore.example/job-cleaner: enabled
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-b
  labels:
    ops.bookstore.example/job-cleaner: enabled
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-08-other
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```bash
kubectl apply -f namespaces.yaml && kubectl get ns -L ops.bookstore.example/job-cleaner p08-08-ops p08-08-a p08-08-b p08-08-other
```

<!-- gate: output -->
```text
namespace/p08-08-ops created
namespace/p08-08-a created
namespace/p08-08-b created
namespace/p08-08-other created
NAME           STATUS   AGE   JOB-CLEANER
p08-08-ops     Active   0s    
p08-08-a       Active   0s    enabled
p08-08-b       Active   0s    enabled
p08-08-other   Active   0s    
```

The `JOB-CLEANER` column shows the label. It is blank for `p08-08-ops` and
`p08-08-other`.

#### Step 14: default-deny, and one allow

Every namespace gets a default-deny NetworkPolicy for ingress and egress, with
an empty pod selector. The cleaner needs one path out. In `p08-08-ops`, the
cleaner's Pods may reach the API server's address on TCP 6443. The lab reads
that address from the `kubernetes` EndpointSlice in the `default` namespace,
the same lookup chapter [08.07](07-database-recovery-with-cloudnativepg.md)
uses, and writes it into the file. NetworkPolicy is taught in chapter
[02.06](../02-networking/06-network-policies.md).

```bash
kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}'
```

The file below uses `172.18.0.2`, an example address on the kind network.
Your cluster's address will differ, so put the one the command prints in the
`cidr`. The allow names the address and port that the `kubernetes` Service
forwards to, not the Service's cluster IP. The cleaner reached the API server
with this allow in place, in the recorded run.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-08-ops}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-08-a}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-08-b}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p08-08-other}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-api-server, namespace: p08-08-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: job-cleaner}}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: "172.18.0.2/32"}}]
      ports: [{port: 6443, protocol: TCP}]
```

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-api-server created
```

#### Step 15: the cleaner image

The cleaner is a Python program in a container. Its image is built from the
Dockerfile below. It installs the kubernetes client from hash-pinned
requirements, a copy of the file that chapter [11.14][ref-03] uses, kept in
`cleaner-requirements.txt` next to the Dockerfile.

```dockerfile
# The job cleaner image. Build with this directory as the build context; the
# hash-pinned kubernetes client requirements are a copy of the ones 11.14 uses:
#   docker build -t p08-08-job-cleaner:1 ops-scripts/python
# python:3.12-slim, pinned by index digest (3.12.16 on Debian trixie when checked).
FROM python:3.12-slim@sha256:d348349087e79cfc52b4a3eda389c62ff9cee8f71f01cafb9e0f4e3e7eb70c14
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY cleaner-requirements.txt /tmp/requirements.txt
# --require-hashes: pip installs only files whose SHA-256 is in the file.
# pip then removes itself: the cleaner installs nothing when it runs.
RUN pip install --no-cache-dir --disable-pip-version-check --require-hashes -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt \
    && python -m pip uninstall --yes --disable-pip-version-check pip
COPY kube_ops.py clean_jobs.py /app/
USER 65532:65532
WORKDIR /app
ENTRYPOINT ["python", "/app/clean_jobs.py"]
```

The base image is pinned by digest, the rule for every third-party image in
the guide. A tag such as `python:3.12-slim` moves, so keep the digest and do
not re-pin to the tag. The digest above was read from the registry on
2026-12-23. The recorded run of this step built on the earlier pin, whose
digest begins `5b5fe805`, and kept pip in the image. The newer base carries
Debian's security fixes, and removing pip drops its findings. `USER
65532:65532` is a numeric user, as the baseline asks, and the last output line
of this step confirms it.

`--require-hashes` makes pip install only the files whose SHA-256 is listed
in the requirements file. A file that changed upstream fails the build rather
than installing quietly.

The build context is the directory `examples/ops-scripts/python`, so every
`COPY` names a file in it. The requirements are a copy of 11.14's lock file
because a build context cannot reach outside its directory, and the
repository's image scan builds every Dockerfile with its own directory as the
context. Build the image, then load it into
the kind node. There is no registry in this step.

```bash
docker build -q -t "$IMG" "$OPS/python" >/dev/null && echo "built $IMG"
kind load docker-image "$IMG" --name "$CLUSTER" 2>&1 | grep -c 'Image:'; docker image inspect "$IMG" --format 'user={{.Config.User}}'
```

`$IMG` is `p08-08-job-cleaner:1`, `$REPO` is the root of the guide checkout,
and `$CLUSTER` is the kind cluster's name.

<!-- gate: output -->
```text
built p08-08-job-cleaner:1
```

<!-- gate: output -->
```text
1
user=65532:65532
```

The `1` is the count of `Image:` lines that `kind load` printed, one for the
one image. The last line confirms the user the image runs as.

The count alone stops nothing. If the load had failed, the cleaner's Pods
would sit in `ErrImagePull` and step 21 would end in a 120 second timeout. So
the lab also asks the node's container runtime for the image, with
`docker exec NODE crictl images`, and stops here with a message when it is not
there.

Trivy 0.76.1, the scanner the guide uses, run as `trivy config` on
`examples/ops-scripts`, reports one finding. That run is not in the lab
transcript. The finding is DS-0026, LOW, for the missing `HEALTHCHECK`. The
existing
`controller-engineering` Dockerfile gets the same finding. A run-to-completion
Job has nothing to health-check, so the Dockerfile does not add one.
Building and pushing the image to a registry is covered in chapter
[07.08](../07-delivery/08-image-builds-and-registry-operations.md), and signing
it in [05.03](../05-security/03-supply-chain.md).

#### Step 16: Jobs to clean and Jobs to keep

The lab writes ten Jobs from one template, the shell function `job_yaml`.
Step 16 creates six of them. The other four come later, each where it is
needed. Each Job carries the baseline from chapter
[01.01](../01-core-workloads/01-pods.md), with a restricted Pod. Its image is
`busybox` pinned by digest, with the tag 1.36 in a comment. `backoffLimit: 0`
and `activeDeadlineSeconds: 900` bound each Job.

The function takes a name, a namespace, a command and, optionally, the value
of the keep label. It writes the manifest from a quoted template and replaces
four placeholders with `sed`, so the template is valid YAML as it stands and
the command must not contain `|` or `&`. This is all of it. The lab keeps the
same text in `examples/security-lab/labs/08-08.sh`.

```bash
job_yaml() { # NAME NAMESPACE COMMAND [KEEP]
  sed -e "s|name-placeholder|$1|" -e "s|namespace-placeholder|$2|" -e "s|command-placeholder|$3|" -e "s|keep-placeholder|${4:-false}|" <<'YAML'
apiVersion: batch/v1
kind: Job
metadata:
  name: name-placeholder
  namespace: namespace-placeholder
  labels: {ops.bookstore.example/keep: "keep-placeholder"}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: work
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sh", "-c", "command-placeholder"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
}
```

Paste the function into your shell before the steps that call it. The ten
Jobs differ only in the four arguments:

| Job | Namespace | Command | Keep label | Created in | Why it exists |
|---|---|---|---|---|---|
| `old-1` | `p08-08-a` | `echo done` | `false` | step 16 | Finished, old, cleaned |
| `old-2` | `p08-08-a` | `echo done` | `false` | step 16 | Finished, old, cleaned |
| `keep-1` | `p08-08-a` | `echo done` | `true` | step 16 | Finished, old, kept by label |
| `running-1` | `p08-08-a` | `sleep 600` | `false` | step 16 | Still active, kept |
| `old-3` | `p08-08-b` | `echo done` | `false` | step 16 | Finished, old, cleaned |
| `old-4` | `p08-08-other` | `echo done` | `false` | step 16 | Outside the cleaner's reach |
| `fresh-1` | `p08-08-a` | `echo done` | `false` | step 20 | Finished, too young |
| `trap-1` | `p08-08-a` | `echo done` | `false` | step 25 | Target of the dry run in the query |
| `trap-2` | `p08-08-a` | `echo done` | `false` | step 25 | Target of the dry run in the body |
| `orphan-demo` | `p08-08-a` | `echo done` | `false` | step 26 | Deleted with no propagation policy |

No Job has a `ttlSecondsAfterFinished` on purpose. A TTL would delete the
finished Jobs before the cleaner runs. Chapter
[01.07](../01-core-workloads/07-jobs-and-cronjobs.md) covers TTLs.

The manifest below is what `job_yaml old-1 p08-08-a 'echo done'` prints. The
other nine differ only in the four arguments.

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: old-1
  namespace: p08-08-a
  labels: {ops.bookstore.example/keep: "false"}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: work
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36
          command: ["sh", "-c", "echo done"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
```

Step 16 joins the first six, with a `---` line between them, into one file and
applies it.

```bash
{
  job_yaml old-1 p08-08-a 'echo done'; echo ---
  job_yaml old-2 p08-08-a 'echo done'; echo ---
  job_yaml keep-1 p08-08-a 'echo done' true; echo ---
  job_yaml running-1 p08-08-a 'sleep 600'; echo ---
  job_yaml old-3 p08-08-b 'echo done'; echo ---
  job_yaml old-4 p08-08-other 'echo done'
} > jobs.yaml
kubectl apply -f jobs.yaml
```

<!-- gate: output -->
```text
job.batch/old-1 created
job.batch/old-2 created
job.batch/keep-1 created
job.batch/running-1 created
job.batch/old-3 created
job.batch/old-4 created
```

Wait for the five Jobs that should finish. `running-1` is not in the list,
because it sleeps for 600 seconds. The lab stops if one of the five does not
complete, and it notes the time they finished, because step 20 needs their
age.

```bash
for spec in old-1:p08-08-a old-2:p08-08-a keep-1:p08-08-a old-3:p08-08-b old-4:p08-08-other; do
  kubectl wait --for=condition=complete "job/${spec%%:*}" -n "${spec##*:}" --timeout=180s
done
OLD_DONE=$(date +%s)
```

<!-- gate: output -->

```text
job.batch/old-1 condition met
job.batch/old-2 condition met
job.batch/keep-1 condition met
job.batch/old-3 condition met
job.batch/old-4 condition met
```

The next command lists the Jobs that carry the keep label. The selector names
the key only, so it matches a Job whatever the value is. That is why all six
Jobs come back.

```bash
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name,SUCCEEDED:.status.succeeded,ACTIVE:.status.active
```

<!-- gate: output -->
```text
p08-08-a       keep-1      1        <none>
p08-08-a       old-1       1        <none>
p08-08-a       old-2       1        <none>
p08-08-a       running-1   <none>   1
p08-08-b       old-3       1        <none>
p08-08-other   old-4       1        <none>
```

The table shows the starting set. Five Jobs have succeeded, and `running-1` is
the one still active. Which of them the cleaner deletes is what the rest of
Part B checks. Step 17 gives the cleaner its identity.

#### The cleaner: clean_jobs.py

The cleaner is one Python file of 126 lines, and it uses the helpers of
Part A. Read it before the steps, because every later step is one of its
branches.

```python
"""Delete finished Jobs, and through them their Pods, in the namespaces that
carry a label. One JSON line per action. --dry-run sends every delete as a
server-side dry run: nothing changes, and a missing permission still shows.

  clean_jobs.py --older-than 7d [--dry-run] [--namespace NS ...]
"""
import argparse
import datetime as dt
import json
import re
import sys

from kubernetes import client, config
from kubernetes.client.exceptions import ApiException

import kube_ops

NAMESPACE_LABEL = "ops.bookstore.example/job-cleaner=enabled"
KEEP_LABEL = "ops.bookstore.example/keep"
UNITS = {"s": 1, "m": 60, "h": 3600, "d": 86400}


def parse_age(text):
    match = re.fullmatch(r"(\d+)([smhd])", text)
    if not match:
        raise argparse.ArgumentTypeError(f"not an age like 90s, 15m, 2h or 7d: {text!r}")
    return dt.timedelta(seconds=int(match.group(1)) * UNITS[match.group(2)])


def finished_at(job):
    """When the Job completed, or None while it is running or if it failed."""
    for cond in job.status.conditions or []:
        if cond.type == "Complete" and cond.status == "True":
            return job.status.completion_time
    return None


def decide(job, now, older_than):
    """Return 'delete' or the reason to keep the Job."""
    if (job.metadata.labels or {}).get(KEEP_LABEL) == "true":
        return "keep-label"
    done = finished_at(job)
    if done is None:
        return "not-complete"
    return "delete" if now - done >= older_than else "too-young"


def log(**fields):
    print(json.dumps(fields, sort_keys=True), flush=True)


def namespaces_to_clean(core, args):
    if args.namespace:
        return args.namespace
    return [ns.metadata.name for ns in
            kube_ops.paginate(core.list_namespace, label_selector=NAMESPACE_LABEL, limit=args.page_size)]


def clean_namespace(batch, ns, args, now, counts):
    for job in kube_ops.paginate(batch.list_namespaced_job, ns, limit=args.page_size):
        verdict = decide(job, now, args.older_than)
        if verdict != "delete":
            counts[verdict] = counts.get(verdict, 0) + 1
            continue
        age = int((now - finished_at(job)).total_seconds())
        # Everything the delete needs goes in one DeleteOptions body:
        # - the UID precondition makes the delete apply to this Job only: if the name
        #   was reused since the list, the server answers 409 and deletes nothing;
        # - Background propagation lets the garbage collector delete the Job's Pods
        #   (the API's default for a Job is to orphan them);
        # - dry_run goes in the body too. When a request has a body, the server reads
        #   the options from the body alone and ignores a ?dryRun=All query parameter.
        opts = client.V1DeleteOptions(
            propagation_policy="Background",
            dry_run=["All"] if args.dry_run else None,
            preconditions=client.V1Preconditions(uid=job.metadata.uid))
        try:
            kube_ops.call_with_retry(batch.delete_namespaced_job, job.metadata.name, ns, body=opts)
            action = "would-delete" if args.dry_run else "delete"
        except ApiException as exc:
            if exc.status == 404:
                action = "gone"
            elif exc.status == 409:
                action = "changed"
            else:
                raise
        log(action=action, namespace=ns, job=job.metadata.name, age_seconds=age, dry_run=args.dry_run)
        counts[action] = counts.get(action, 0) + 1


def run(batch, core, args, now):
    counts, failed = {}, False
    try:
        targets = namespaces_to_clean(core, args)
    except ApiException as exc:
        log(action="error", where="list namespaces", status=exc.status, reason=exc.reason)
        return 1
    for ns in targets:
        try:
            clean_namespace(batch, ns, args, now, counts)
        except ApiException as exc:
            # 403 is the Role doing its job; any other status is a real failure. Either
            # way go on to the next namespace, and make the exit status say it happened.
            log(action="refused" if exc.status == 403 else "error", namespace=ns,
                status=exc.status, reason=exc.reason)
            failed = True
    log(action="summary", namespaces=len(targets), dry_run=args.dry_run, **counts)
    return 1 if failed else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--older-than", type=parse_age, required=True)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--namespace", action="append", help="clean this namespace instead of selecting by label")
    parser.add_argument("--page-size", type=int, default=200)
    args = parser.parse_args(argv)
    try:
        config.load_incluster_config()
    except config.ConfigException:
        config.load_kube_config()
    return run(client.BatchV1Api(), client.CoreV1Api(), args, dt.datetime.now(dt.timezone.utc))


if __name__ == "__main__":
    sys.exit(main())
```

The points to read in it:

- **Namespaces are chosen by label.** `namespaces_to_clean` lists the
  namespaces that carry `ops.bookstore.example/job-cleaner=enabled`, through
  `paginate`. `--namespace` overrides the selector.
- **`decide` gives a verdict for every Job.** It returns `delete`,
  `keep-label`, `not-complete` or `too-young`. A Job is finished only when it
  has a `Complete` condition, so a failed or running Job is `not-complete`
  and is never deleted, however old it is.
- **One delete carries everything in one body.** The UID precondition, the
  `Background` propagation policy and `dry_run=["All"]` are all in the
  `V1DeleteOptions`. A Job recreated under the same name since the list has a
  different UID, so the server answers 409 and the cleaner logs `changed`.
  A fake pins the `changed` branch in `test_clean_jobs.py`. The recorded run
  does not send a wrong UID to a real server, so the 409 is cited, not run (see
  Cited, not run). A 404 is logged as `gone`. Any other status
  is raised.
- **One JSON line per action, and a summary.** The summary counts each
  verdict.
- **The exit status tells the truth.** A refused namespace (403) or any other
  API error in a namespace sets `failed`, the run goes on to the next
  namespace, and the exit status is 1 at the end.

The tests of `test_clean_jobs.py` in Part A run this code against a fake.
The steps below run it against a real API server.

#### Step 17: the identity

The cleaner calls the API, so it gets a ServiceAccount of its own, in
`p08-08-ops`, and nothing uses `default`. Its token is mounted on purpose,
because the cleaner needs it. This is the baseline's one allowed `true`:
`automountServiceAccountToken` is `true` only with a dedicated ServiceAccount.
Chapter [05.01](../05-security/01-authn-authz-rbac.md) teaches the RBAC
objects, so this step shows only what this cleaner needs from them.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: job-cleaner, namespace: p08-08-ops}
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: p08-08-job-cleaner-namespaces}
rules:
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: p08-08-job-cleaner-namespaces}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p08-08-job-cleaner-namespaces}
subjects: [{kind: ServiceAccount, name: job-cleaner, namespace: p08-08-ops}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: job-cleaner, namespace: p08-08-a}
rules:
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["list", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: job-cleaner, namespace: p08-08-a}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: job-cleaner}
subjects: [{kind: ServiceAccount, name: job-cleaner, namespace: p08-08-ops}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: job-cleaner, namespace: p08-08-b}
rules:
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["list", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: job-cleaner, namespace: p08-08-b}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: job-cleaner}
subjects: [{kind: ServiceAccount, name: job-cleaner, namespace: p08-08-ops}]
```

```bash
kubectl apply -f rbac.yaml
```

<!-- gate: output -->

```text
serviceaccount/job-cleaner created
clusterrole.rbac.authorization.k8s.io/p08-08-job-cleaner-namespaces created
clusterrolebinding.rbac.authorization.k8s.io/p08-08-job-cleaner-namespaces created
role.rbac.authorization.k8s.io/job-cleaner created
rolebinding.rbac.authorization.k8s.io/job-cleaner created
role.rbac.authorization.k8s.io/job-cleaner created
rolebinding.rbac.authorization.k8s.io/job-cleaner created
```

Each part is as small as the cleaner allows:

- **One cluster-wide read.** The ClusterRole has `list` on `namespaces` and
  nothing else, because choosing namespaces by label needs it. It exposes the
  name and labels of every namespace to this identity. That is the widest
  thing the cleaner can see, and it is the price of selecting by label.
- **Two verbs on one resource, in two namespaces.** Each Role allows `list`
  and `delete` on `batch` `jobs`, and a RoleBinding gives it to the
  ServiceAccount. There is no `get`, because the cleaner reads Jobs from the
  list. There are no Pod verbs, because the garbage collector deletes the
  Pods, not the cleaner.
- **No `resourceNames`.** RBAC cannot name Jobs by label. It also cannot
  limit `list` by name without a `metadata.name` field selector in the
  request, and it cannot limit `deletecollection` by name at all
  ([RBAC: referring to resources][rbac-names]).

The Role does not stop the cleaner from deleting a Job it should leave alone.
Inside `p08-08-a`, a Job that belongs to another team is as deletable as any
other. The scope inside a namespace comes from the cleaner's own code: the
keep label, the finished-only rule and the age. Treat the Role as the limit
the server enforces, and the code as the rest.

#### Step 18: what it may and may not do

Ask the server what the identity may do before you run anything. `kubectl
auth can-i` with `--as` needs the impersonation permission, so run it with
an admin identity ([kubectl auth can-i][can-i]).

```bash
WHO=system:serviceaccount:p08-08-ops:job-cleaner
for q in "list jobs -n p08-08-a" "delete jobs -n p08-08-a" "delete jobs -n p08-08-b" "delete jobs -n p08-08-other" "delete jobs -n p08-08-ops" "create jobs -n p08-08-a" "delete pods -n p08-08-a" "get secrets -n p08-08-a" "list namespaces"; do printf '%-34s ' "$q"; kubectl auth can-i $q --as=$WHO 2>/dev/null; done
```

<!-- gate: output -->

```text
list jobs -n p08-08-a              yes
delete jobs -n p08-08-a            yes
delete jobs -n p08-08-b            yes
delete jobs -n p08-08-other        no
delete jobs -n p08-08-ops          no
create jobs -n p08-08-a            no
delete pods -n p08-08-a            no
get secrets -n p08-08-a            no
list namespaces                    yes
```

The four `yes` rows are what the Roles grant. The
five `no` rows are the refusals: an unlabelled namespace, the cleaner's own
namespace, creating a Job, deleting a Pod and reading a Secret. The lab turns
these answers into three checks, and each one passed:

<!-- gate: output -->

```text
check ok: the cleaner may delete Jobs in a labelled namespace
check ok: the cleaner may not delete Jobs in an unlabelled namespace
check ok: the cleaner may not delete Pods or read Secrets
```

#### Step 19 (deliberate): a delete outside its namespaces

This step is deliberate. It sends a real delete of `old-4`, the Job in the
unlabelled `p08-08-other`, as the cleaner's identity. The server must refuse
it, and `old-4` must still be there.

```bash
kubectl delete job old-4 -n p08-08-other --as=$WHO; kubectl get job old-4 -n p08-08-other --no-headers -o custom-columns=JOB:.metadata.name
```

<!-- gate: output -->

```text
Error from server (Forbidden): jobs.batch "old-4" is forbidden: User "system:serviceaccount:p08-08-ops:job-cleaner" cannot delete resource "jobs" in API group "batch" in the namespace "p08-08-other"
old-4
```

The `can-i` table said `no`, and this is the same answer from the real
request. The Job is untouched.

#### Step 20: the CronJob, first with --dry-run

The CronJob carries the baseline in full. It runs as UID 65532, which the
image declares in step 15, with a read-only root filesystem, no capabilities
and a `RuntimeDefault` seccomp profile. Chapter
[01.01](../01-core-workloads/01-pods.md) explains each field and
[05.02](../05-security/02-pod-security.md) shows what they stop, so this step
does not repeat them. The fields that belong to this chapter are these:

- `concurrencyPolicy: Forbid` skips a new run while the previous run is
  still unfinished. It applies only to Jobs of the same CronJob
  ([CronJob concurrency policy][cron-concurrency]).
- `startingDeadlineSeconds: 300` lets a run that missed its time start up to
  five minutes late, and no later.
- `backoffLimit: 0` and `activeDeadlineSeconds: 120` make a failed run fail
  once and stop, so the failure is visible. The cleaner does not retry on
  its own.
- `ttlSecondsAfterFinished: 3600` on the cleaner's own Jobs is the TTL of
  chapter [01.07](../01-core-workloads/07-jobs-and-cronjobs.md). Jobs you
  own should clean themselves up like this.
- `args: ["--older-than=60s", "--dry-run"]` makes the first run a dry run.
  The age of 60 seconds suits the lab. A real schedule would use days.
- `automountServiceAccountToken: true` is the one `true` of step 17, on this
  Pod only.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: job-cleaner
  namespace: p08-08-ops
  labels: {app.kubernetes.io/name: job-cleaner}
spec:
  schedule: "17 3 * * *"
  timeZone: Etc/UTC
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 300
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      ttlSecondsAfterFinished: 3600
      template:
        metadata:
          labels: {app.kubernetes.io/name: job-cleaner}
        spec:
          restartPolicy: Never
          serviceAccountName: job-cleaner
          automountServiceAccountToken: true
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile: {type: RuntimeDefault}
          containers:
            - name: cleaner
              image: p08-08-job-cleaner:1
              args: ["--older-than=60s", "--dry-run"]
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: {drop: ["ALL"]}
              resources:
                requests: {cpu: 20m, memory: 48Mi}
                limits: {memory: 96Mi}
              volumeMounts: [{name: tmp, mountPath: /tmp}]
          volumes: [{name: tmp, emptyDir: {}}]
```

```bash
kubectl apply -f cronjob.yaml && kubectl get cronjob job-cleaner -n p08-08-ops -o jsonpath='concurrencyPolicy={.spec.concurrencyPolicy} schedule={.spec.schedule} args={.spec.jobTemplate.spec.template.spec.containers[0].args}{"\n"}'
```

<!-- gate: output -->

```text
cronjob.batch/job-cleaner created
concurrencyPolicy=Forbid schedule=17 3 * * * args=["--older-than=60s","--dry-run"]
```

The lab did not wait for 03:17. It starts each run by hand with `kubectl
create job --from=cronjob/job-cleaner`, which runs the same Pod template. The
schedule firing on its own, and `Forbid` skipping a run, are listed under
Cited, not run.

The cleaner treats a Job as old after 60 seconds. Before step 21 the five
Jobs of step 16 that finished must be at least 75 seconds old, and then one
more Job must be too young. The next command waits until `OLD_DONE`, the time
noted in step 16, is 75 seconds back. It then creates `fresh-1` from the same
template and waits for it to finish. `fresh-1` is finished and not old, so the
runs below have a Job that is too young.

```bash
while [ $(( $(date +%s) - OLD_DONE )) -lt 75 ]; do sleep 3; done
job_yaml fresh-1 p08-08-a 'echo done' | kubectl apply -f - && kubectl wait --for=condition=complete job/fresh-1 -n p08-08-a --timeout=120s
```

<!-- gate: output -->

```text
job.batch/fresh-1 created
job.batch/fresh-1 condition met
```

#### Step 21: the dry run

Start the first run from the CronJob, wait for it and read its log.

```bash
kubectl create job dry-run-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=complete job/dry-run-1 -n p08-08-ops --timeout=120s && kubectl logs job/dry-run-1 -n p08-08-ops
```

<!-- gate: output -->

```text
job.batch/dry-run-1 created
job.batch/dry-run-1 condition met
{"action": "would-delete", "age_seconds": 82, "dry_run": true, "job": "old-1", "namespace": "p08-08-a"}
{"action": "would-delete", "age_seconds": 82, "dry_run": true, "job": "old-2", "namespace": "p08-08-a"}
{"action": "would-delete", "age_seconds": 82, "dry_run": true, "job": "old-3", "namespace": "p08-08-b"}
{"action": "summary", "dry_run": true, "keep-label": 1, "namespaces": 2, "not-complete": 1, "too-young": 1, "would-delete": 3}
```

The log has one line per action. Three Jobs would be deleted. The summary
says why the others stay: `keep-1` has the keep label, `running-1` is not
complete, and `fresh-1` is too young. `old-4` is not in the log at all,
because its namespace carries no label, so the cleaner never looked there.

The run was sent to the server as a dry run, and not just printed. That adds
something a printed line cannot: the server authorizes a dry run exactly as it
authorizes the real request
([dry-run authorization][ref-13]). A missing `delete` verb would have
shown up here as a 403, before anything was deleted.

Then check that the dry run deleted nothing. Seven Jobs carry the keep label
key, and the three Pods of `old-1`, `old-2` and `old-3` are still there.

```bash
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name; kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers | wc -l | tr -d ' '
```

<!-- gate: output -->

```text
p08-08-a       fresh-1
p08-08-a       keep-1
p08-08-a       old-1
p08-08-a       old-2
p08-08-a       running-1
p08-08-b       old-3
p08-08-other   old-4
3

check ok: the dry run deleted nothing
```

#### Step 22: the real run

The dry run read right, so go live. One JSON patch replaces the CronJob's
`args` with the age alone, and a second run is started from it.

```bash
kubectl patch cronjob job-cleaner -n p08-08-ops --type=json -p '[{"op":"replace","path":"/spec/jobTemplate/spec/template/spec/containers/0/args","value":["--older-than=60s"]}]' && kubectl create job real-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=complete job/real-1 -n p08-08-ops --timeout=120s && kubectl logs job/real-1 -n p08-08-ops
```

<!-- gate: output -->

```text
cronjob.batch/job-cleaner patched
job.batch/real-1 created
job.batch/real-1 condition met
{"action": "delete", "age_seconds": 86, "dry_run": false, "job": "old-1", "namespace": "p08-08-a"}
{"action": "delete", "age_seconds": 86, "dry_run": false, "job": "old-2", "namespace": "p08-08-a"}
{"action": "delete", "age_seconds": 86, "dry_run": false, "job": "old-3", "namespace": "p08-08-b"}
{"action": "summary", "delete": 3, "dry_run": false, "keep-label": 1, "namespaces": 2, "not-complete": 1, "too-young": 1}
```

The same three Jobs, now as `delete` and not `would-delete`.

#### Step 23: what is left

The lab waits up to a minute for the garbage collector, and then lists the
Jobs and the Pods of the three deleted Jobs.

```bash
kubectl get jobs -A -l ops.bookstore.example/keep --no-headers -o custom-columns=NAMESPACE:.metadata.namespace,JOB:.metadata.name; kubectl get pods -A -l 'job-name in (old-1,old-2,old-3)' --no-headers | wc -l | tr -d ' '
```

<!-- gate: output -->

```text
p08-08-a       fresh-1
p08-08-a       keep-1
p08-08-a       running-1
p08-08-other   old-4
No resources found
0

check ok: three old Jobs are gone with their Pods
check ok: keep-1, fresh-1, running-1 and old-4 survived
```

Four Jobs remain: `keep-1`, `fresh-1`, `running-1` and `old-4`. The three
Pods are gone as well. The cleaner deleted only the Jobs. With
`Background` propagation the API server deletes the owner at once and the
garbage collector deletes the dependents
([garbage collection][gc-bg]). The cleaner's Role has no Pod verbs, and it
did not need them.

#### Step 24 (deliberate): a label without a Role

This step is deliberate. Someone labels `p08-08-other` as enabled, and nobody
creates a Role there. The label selects the namespace, so the cleaner now
visits it. The Role decides what it may do, and there is none.

```bash
kubectl label ns p08-08-other ops.bookstore.example/job-cleaner=enabled && kubectl create job refused-1 --from=cronjob/job-cleaner -n p08-08-ops && kubectl wait --for=condition=failed job/refused-1 -n p08-08-ops --timeout=120s && kubectl logs job/refused-1 -n p08-08-ops; kubectl get job old-4 -n p08-08-other --no-headers -o custom-columns=JOB:.metadata.name
```

<!-- gate: output -->

```text
namespace/p08-08-other labeled
job.batch/refused-1 created
job.batch/refused-1 condition met
{"action": "refused", "namespace": "p08-08-other", "reason": "Forbidden", "status": 403}
{"action": "summary", "dry_run": false, "keep-label": 1, "namespaces": 3, "not-complete": 1, "too-young": 1}
old-4
```

<!-- gate: output -->

```text
check ok: the refused run failed its Job and old-4 survived
```

Three things held. The API server answered 403 for the list in
`p08-08-other`, so the cleaner logged `refused` and went on. The summary says
`namespaces: 3`, so the run visited all three. And the exit status was 1, so
`refused-1` went to `Failed`, which is visible to anyone who watches Jobs.
`old-4` survived. The lab removes the label again after this step.

#### Step 25 (deliberate): a dry run that deletes

This step is deliberate. It shows the lab's one real finding. First create two
finished Jobs, `trap-1` and `trap-2`, from the Job template.

```bash
for n in trap-1 trap-2; do job_yaml $n p08-08-a 'echo done' | kubectl apply -f -; done; kubectl wait --for=condition=complete job/trap-1 job/trap-2 -n p08-08-a --timeout=120s
```

<!-- gate: output -->

```text
job.batch/trap-1 created
job.batch/trap-2 created
job.batch/trap-1 condition met
job.batch/trap-2 condition met
```

Then send two deletes from Python. The first passes the dry run as the
keyword `dry_run="All"` next to a body. The second puts `dry_run=["All"]`
inside the body.

```bash
python -c "
from kubernetes import client, config
config.load_kube_config(); batch = client.BatchV1Api()
batch.delete_namespaced_job('trap-1', 'p08-08-a', dry_run='All', body=client.V1DeleteOptions(propagation_policy='Background'))
batch.delete_namespaced_job('trap-2', 'p08-08-a', body=client.V1DeleteOptions(propagation_policy='Background', dry_run=['All']))
"; kubectl get jobs trap-1 trap-2 -n p08-08-a --ignore-not-found -o name
```

<!-- gate: output -->

```text
job.batch/trap-2
```

<!-- gate: output -->

```text
check ok: the dry run in the body kept its Job, the one in the query did not
```

Only `trap-2` is left. The call that was meant to be a dry run deleted
`trap-1`. The keyword travels as the `?dryRun=All` query parameter. The API
server decodes `DeleteOptions` from the body when there is one, and reads the
query only when there is none (`delete.go` at v1.37.2, line 95 for the body
and line 121 for the query, [source][ref-12]). So the query was ignored
and the delete happened.

This is how it was found. The cleaner's own first dry run, on a local cluster
before the recorded run, deleted the three old Jobs, and the lab's check that
a dry run deletes nothing failed. The cleaner now sends `dry_run=["All"]` in
the body, and `test_dry_run_is_in_the_delete_body_and_logs_would_delete`
pins it. Step 21 is the same request done right.

#### Step 26 (deliberate): Pods left behind

This step is deliberate. It creates one more finished Job, `orphan-demo`,
deletes it through the API with no propagation policy, and then looks at its
Pod.

```bash
job_yaml orphan-demo p08-08-a 'echo done' | kubectl apply -f - && kubectl wait --for=condition=complete job/orphan-demo -n p08-08-a --timeout=120s
```

<!-- gate: output -->

```text
job.batch/orphan-demo created
job.batch/orphan-demo condition met
```

Now delete it.

```bash
python -c "from kubernetes import client, config; config.load_kube_config(); client.BatchV1Api().delete_namespaced_job('orphan-demo', 'p08-08-a')" && sleep 5 && kubectl get job orphan-demo -n p08-08-a --ignore-not-found --no-headers | wc -l | tr -d ' ' && kubectl get pods -n p08-08-a -l job-name=orphan-demo --no-headers -o custom-columns=POD:.metadata.generateName,OWNER:.metadata.ownerReferences
```

<!-- gate: output -->

```text
0
orphan-demo-   <none>
```

<!-- gate: output -->

```text
check ok: the Pod outlived its deleted Job
```

The Job is gone, and its Pod is still there with no owner. The Job
documentation says why: a Job you created directly, not through a CronJob,
has a default deletion policy of `orphanDependents`, which leaves its Pods
behind ([Jobs: clean up finished Jobs automatically][job-clean]). The cleaner
therefore sets `Background` in the body. For Jobs you own, setting
`ttlSecondsAfterFinished`, from chapter
[01.07](../01-core-workloads/07-jobs-and-cronjobs.md), is the Kubernetes
feature that does this cleanup, including the cascading delete.

### Part B: server-side apply from Python

The last part of Part B uses `apply_configmap.py`, a 41-line script on top of
`kube_ops.apply`. It applies one ConfigMap key as the field manager
`ops-script`. Chapter
[00.06](../00-foundations/06-declarative-api-model.md#server-side-apply-run)
teaches the model, and this part shows the Python side of the same
conflict.

```python
"""Apply one ConfigMap key with server-side apply, as the field manager
'ops-script'. Exits 1 on a field conflict unless --force.

  apply_configmap.py NAMESPACE NAME KEY=VALUE [--force] [--dry-run]
"""
import argparse
import sys

from kubernetes import client, config

import kube_ops

MANAGER = "ops-script"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("namespace")
    parser.add_argument("name")
    parser.add_argument("pair", help="KEY=VALUE")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    key, _, value = args.pair.partition("=")
    body = {"apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": args.name, "namespace": args.namespace},
            "data": {key: value}}
    config.load_kube_config()
    core = client.CoreV1Api()
    try:
        out = kube_ops.apply(core.patch_namespaced_config_map, args.name, args.namespace, body,
                             MANAGER, force=args.force, dry_run=args.dry_run)
    except kube_ops.FieldConflict as exc:
        print(f"conflict: {exc}")
        return 1
    print(f"applied {out.metadata.name} resourceVersion={out.metadata.resource_version} data={out.data}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
```

#### Steps 27 to 30: apply, take, refuse, force

Step 27 applies `log_level=info` twice. The second apply sends the same
object, so the server stores nothing new, and the `resourceVersion` does not
change between the two applies. The one manager on the object is `ops-script`.

```bash
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; kubectl get cm settings -n p08-08-a --show-managed-fields -o json | jq -c '.metadata.managedFields[] | {manager, operation}'
```

<!-- gate: output -->

```text
applied settings resourceVersion=1125 data={'log_level': 'info'}
applied settings resourceVersion=1125 data={'log_level': 'info'}
{"manager":"ops-script","operation":"Apply"}
```

Step 28 plays a second tool. A person runs `kubectl apply --server-side` as
the manager `hand-edit` with `--force-conflicts`, and takes the field.

```bash
kubectl apply --server-side --field-manager=hand-edit --force-conflicts -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: settings, namespace: p08-08-a}
data: {log_level: debug}
YAML
kubectl get cm settings -n p08-08-a -o jsonpath='{.data}{"\n"}'
```

<!-- gate: output -->

```text
configmap/settings serverside-applied
{"log_level":"debug"}
```

Step 29 is deliberate. The script applies `info` again, without `--force`.
Another manager owns the field now, so the server refuses with a 409. The
script prints the conflict and exits 1.

```bash
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info; echo "exit=$?"
```

<!-- gate: output -->

```text
conflict: .data.log_level: conflict with "hand-edit"
exit=1
```

This 409 is a conflict about who owns a field, and it is not a stale read.
Reading again and sending the same apply would get the same answer, which is
why `kube_ops.apply` never retries it.

Step 30 takes the field back on purpose, with `--force`. Afterwards
`ops-script` is the only manager that holds the field.

```bash
python "$OPS/python/apply_configmap.py" p08-08-a settings log_level=info --force; kubectl get cm settings -n p08-08-a --show-managed-fields -o json | jq -c '.metadata.managedFields[] | {manager, operation}'
```

<!-- gate: output -->

```text
applied settings resourceVersion=1129 data={'log_level': 'info'}
{"manager":"ops-script","operation":"Apply"}
```

<!-- gate: output -->

```text
check ok: ops-script owns log_level again
```

#### Step 31: footprint

The lab sampled the node container's memory every four seconds and read the
host's memory pressure at the end. These are measurements, not limits.

```bash
docker stats --no-stream --format 'node container now: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
awk '{v=$1; if (v ~ /GiB$/) {sub(/GiB/, "", v); v *= 1024} else {sub(/MiB/, "", v)} if (v > m) m = v} END {printf "node container peak: %d MiB in %d samples\n", m, NR}' samples.txt
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
```

<!-- gate: output -->

```text
node container now: 611.3MiB / 15.61GiB memory, 7.97% cpu
node container peak: 652 MiB in 28 samples
some avg10=0.00 avg60=0.00 avg300=0.00 total=1713
full avg10=0.00 avg60=0.00 avg300=0.00 total=1369
```

The node container peaked at 652 MiB across 28 samples and was at 611 MiB at
the end. The memory pressure averages are all 0.00. The whole run took 174
seconds, and it finished with `failed checks: 0`. The cleaner Pod has a 96 MiB
limit and the Jobs 32 MiB, so the cluster is the cost, not the Pods.

### What did not work the first time

A pass on a local cluster came before the first runner recording, and it
found items 1 to 5.

1. **The dry run deleted the Jobs.** The `?dryRun=All` query is ignored next
   to a body. Step 25 shows it, and the cleaner now sends the dry run in the
   body.
2. **`pitfalls.sh` showed the pitfall instead of the case.** It first ran
   each case in a subshell joined with `||`, and that is itself a place where
   `-e` is ignored. Each case now runs in a fresh `bash -c`.
3. **A failing `[[ ]]` did not fail a bats test on the Mac's bash 3.2.** The
   tests use `grep -qF` in a helper instead.
4. **The `run` helper evaluated commands in the script's own shell.** A `cd`
   in one step leaked into the next, and the copies for the planted bugs
   landed inside the examples tree. `run` now evaluates in a subshell.
5. **moto does not page `describe_volumes`.** The sweep moved to S3 for that
   reason (step 12).
6. **A Dockerfile `FROM ... # comment` line is a parse error.** The comment
   moved to its own line.
7. **A file could replace an earlier archive of the same name.** Reading the
   check against a second file with the same name showed it. The check
   skipped an archive only when `cmp` said the content was equal, and
   otherwise the `mv` wrote over the old archive. The script
   now reports `conflict: NAME`, keeps the original and exits 1, and test 7
   pins it.
8. **What worked at once on the runner:** the image build, `kind load`, and
   the NetworkPolicy allow to the API server's address.

## Cited, not run

These nine behaviours are not run in the lab. Each one is cited to its
upstream source, so the citation is the evidence here, not the lab's output.

1. **Real 429 and Retry-After.** A live 429 from the API server, and the
   `Retry-After` header that comes with it. Clients should respect the header
   and back off exponentially. See [api-concepts][api-concepts] and
   [flow control][ref-06].

2. **Expired continue token, 410.** A `continue` value past its expiry, which
   the server answers with 410 Gone. The default expiry is 5 minutes. See
   [chunked lists][ref-05].

3. **CronJob schedule firing, and Forbid skipping.** The schedule starting a
   run on its own, and `concurrencyPolicy: Forbid` skipping a new run while
   the previous one is unfinished. See [CronJob concurrency][cron-concurrency].

4. **Real AWS throttling, EC2 DescribeVolumes paging, boto3 adaptive mode and
   S3 lifecycle.** Throttling from a live account, paging with `MaxResults`
   and `NextToken`, the adaptive retry mode, and S3 lifecycle rules. See
   [boto3 retries][boto3-retries] for throttling and adaptive mode, and
   [DescribeVolumes][ec2-dv] for paging. S3 lifecycle rules are described in
   [managing the lifecycle of objects][s3-lifecycle].

5. **inherit_errexit.** The `shopt` option that makes command substitution
   inherit `set -e`. It is on by default only in POSIX mode, from bash 4.4.
   See [the shopt builtin][shopt].

6. **NetworkPolicy allow, shown failing without it.** Removing the allow rule
   that lets the cleaner reach the API server, and showing its call fail. Lab
   step 14 applies that allow; the failing case was not run. See
   [network policies][netpol] and chapter
   [02.06](../02-networking/06-network-policies.md).

7. **EC2 DryRun parameter.** EC2's own `DryRun` parameter checks the caller's
   permissions and returns `DryRunOperation` on success. The script's
   `--dry-run` does not use it. See [DescribeVolumes][ec2-dv], DryRun
   parameter.

8. **Stale-write 409 retry (`update_with_retry`) against a real server.** A
   write that the API server rejects with 409 because the object changed since
   it was read, and the helper reading again and retrying. Only a fake in the
   tests produces the 409. See the Conflicts section of
   [11.14][ref-07] and [api-concepts][api-concepts].

9. **UID precondition mismatch answers 409 and deletes nothing.** A delete
   whose `preconditions.uid` does not match the object on the server. The
   `DeleteOptions` page says a 409 Conflict is returned when the precondition
   cannot be met. The fake pins the cleaner's `changed` branch, not the
   server's answer. See [DeleteOptions][l07].

## How it works under the hood

Most of the script's safety comes from a few details of the shell and the
API server that are easy to miss. Each point below is one the lab depends on.
Reading the source or the manual is the fastest way to check them again after
an upgrade.

- **Where `set -e` does not apply.** Bash ignores `-e` for the test of an
  `if`. That failure is a result the script reads, not an error it should stop
  on. Bash also ignores it for every command of an `&&` or `||` list except the
  last, for each pipeline stage except the last (subject to pipefail), and for
  a command whose status is inverted with `!`. A function or compound command
  run in one of these places runs entirely with `-e` ignored. A function called
  as `if check_bucket; then` keeps going after a failing line inside it, so the
  script checks each step itself. See [the set builtin][set].

- **EXIT runs on the way out.** `exit` runs any EXIT trap before the shell
  ends, and a stop from `set -e` is an exit too. The script sets one trap that
  removes its scratch directory, so the cleanup runs on failure as well as on
  success. See [the Bourne shell builtins][exit].

- **Scratch next to the target.** `mv` within one filesystem is a rename, and a
  rename is atomic. The scratch directory is made beside the target, not in
  `/tmp`, so the final `mv` never crosses a filesystem and a reader never sees
  a half-written target.

- **One source of DeleteOptions.** The API server decodes DeleteOptions from
  the request body when the body is not empty. It reads the query string only
  when the body is empty, and it does not merge the two. So a `?dryRun=All`
  query next to a body that carries DeleteOptions is ignored, and the delete
  happens. Step 25 of the lab shows a dry run that deletes for this reason. See
  [the handler source][ref-12].

- **Deletion and orphans.** With Background propagation, the API server deletes
  the owner at once and the garbage collector deletes the dependents. Background
  is the usual default. An unmanaged Job, one created directly rather than by a
  CronJob, defaults to `orphanDependents`, so its Pods stay behind. Step 26 of
  the lab shows a delete with no propagation policy leaving its Pods behind,
  with no owner references. See [garbage collection][gc-bg] and
  [cleaning up finished Jobs][job-clean].

- **What a conflict compares.** Server-side apply records which manager owns
  each field, in `managedFields`. A conflict happens when an apply changes a
  field that another manager also claims. The check looks at the fields the
  apply changes, not at the whole object, so an apply that touches only its own
  fields goes through. See [server-side apply][ref-08] and [conflicts][ref-09].

- **Where the retry handler sits.** botocore's client emits `before-call`
  first, and a handler that returns a response replaces the HTTP request
  ([client.py at 1.45.5][botocore-client]). The Stubber registers such a
  handler. The `needs-retry` and `before-send` events fire later, inside the
  HTTP endpoint ([endpoint.py at 1.45.5][botocore-endpoint]). A stubbed call
  therefore never reaches the retry handler, and the retry path goes untested.
  The test injects at `before-send` instead. A `before-send` handler that
  answers 503 SlowDown twice makes standard mode retry twice, and step 12 shows
  `RetryAttempts` 2 for that run.

## Production notes

> **In production:** keep the Role in the same manifest set as the CronJob, and
> review the two together, as code. A Role that changes in a separate pull
> request is easy to miss, and the Role is where the cleaner's reach is set.

> **In production:** prefer `ttlSecondsAfterFinished` for Jobs you own. While
> the field is unset, the TTL controller does not clean a finished Job up, so
> finished Jobs and their Pods stay in the cluster.

> **In production:** alert on a failed cleaner Job by its exit status, and
> link each alert to the remediation in [15.11][15-11]. A cleaner that fails
> with no alert stops working without anyone noticing.

> **In production:** run `--dry-run` for a week and read its log lines before
> the first live run. Check each would-delete line against what you expected to
> be there. A dry run nobody reads protects nothing.

> **In production:** pin the image by digest and sign it. Chapter
> [07.08](../07-delivery/08-image-builds-and-registry-operations.md) pins and
> moves images by digest, and [05.03](../05-security/03-supply-chain.md) covers
> signing and provenance.

> **In production:** change the namespace label and the Role in the same change.
> The label opts a namespace in, and the Role sets what the cleaner may do
> there. A labelled namespace the Role does not cover is refused (lab step 24),
> and the script only sweeps namespaces that carry the label.

> **In production:** for cloud sweeps, use a lifecycle rule when age alone
> decides what goes. Tag the objects and delete in a second pass when a person
> must look first. Limit the IAM policy to the bucket prefix the sweep owns.

> **In production:** a script that must keep state matching a spec is a
> controller. Its loop and its status are the work, not a wrapper around a
> one-off command. See [the controller chapter][ref-03]. For a controller that
> manages cloud resources, see chapter
> [11.17](../11-advanced-production-patterns/17-controllers-for-external-systems.md).

> **In production:** a Kubernetes client major can break your script. The 37.0.0
> release moved the Python client to generated code with Pydantic validation of
> call arguments, and `ApiException.body` now holds decoded text. Pin the client
> version, and read the [changelog][ref-02] before each bump.

> **In production:** the Dockerfile's base pin ages. An image built on an old
> digest keeps the old operating system packages, fixed or not. Schedule a bump
> on a timer, scan the result, and read what changed before merging.

## Quick Reference

Secure forms only.

### Bash skeleton

Strict mode is the start, not the whole answer. Under `set -e`, a failure
inside an `if` test, an `&&` list (except its last command), a `!` or a
pipeline stage without `pipefail` does not stop the script. A failing
command inside a command substitution does not stop the substitution's
subshell unless `inherit_errexit` is set, which is bash 4.4 or later. macOS
ships bash 3.2 at `/bin/bash`, so install a newer one before you rely on it.
Part A shows the first set of holes in the lab. The lab did not run
`inherit_errexit`, so it is listed under Cited, not run.

```sh
#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit   # bash 4.4 or later

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
  esac
done

WORK=$(mktemp -d)
trap 'rm -rf -- "${WORK:?}"' EXIT

act() {                    # every destructive step goes through act
  if (( DRY_RUN )); then
    echo "dry-run: $*"
  else
    echo "action: $*"
    "$@"
  fi
}
```

### Lint and test

Run shellcheck on each script, with the gcc format so editors and CI can
read the findings, and run the bats tests on the directory that holds them.

```bash
shellcheck -f gcc archive-old.sh pitfalls.sh
bats test
```

shellcheck prints one line per finding, with its code, and nothing for a
clean script. The codes that
matter most for a cleaner are SC2086 (quote to stop word splitting),
SC2155 (declare and assign separately), SC2115 (use `"${var:?}"` so an
empty variable never expands to `/*`) and SC2164 (`cd ... || exit`).

### Python skeleton

The Python side keeps the same rules. List with pagination, retry the
calls that the server throttles, and send applies with a field manager.
The helpers come from the lab's `kube_ops` module. Check its signatures
there before you copy the calls.

This is a fragment, not a script. `batch` and `core` are `BatchV1Api` and
`CoreV1Api` objects, and `body` is the object to apply.

```python
import kube_ops

# A chunked list that follows the continue token, with each page retried on 429.
for job in kube_ops.paginate(batch.list_namespaced_job, namespace, limit=200):
    ...   # decide: keep, skip or delete

# One call, retried on 429 and honouring Retry-After.
kube_ops.call_with_retry(batch.delete_namespaced_job, name, namespace, body=opts)

# Server-side apply as a named field manager. A 409 raises FieldConflict.
kube_ops.apply(core.patch_namespaced_config_map, name, namespace, body,
               "my-script", dry_run=dry_run)
```

The kubernetes Python client 37.0.3 supports Kubernetes 1.37 in full, and
its README and changelog list the other versions it works with. Its
`list_namespaced_job` takes a `limit` and a `_continue` token. A page can
hold fewer items than `limit`, even none, when a selector filters the rest
out, so decide whether to continue by the presence of `continue`.

### Delete with a precondition and a dry run

Send the delete with a `V1DeleteOptions` body. The body carries the
propagation policy, a UID precondition and the dry run. A dry run is only
honoured in the body, because a query parameter is ignored when the body is
not empty (the earlier sections show that trap).

```python
from kubernetes import client

body = client.V1DeleteOptions(
    propagation_policy="Background",
    preconditions=client.V1Preconditions(uid=job.metadata.uid),
    dry_run=["All"],        # the server checks everything but storage
)
batch.delete_namespaced_job(job.metadata.name, namespace, body=body)
```

Run the call once with `dry_run=["All"]` and read the result. Then send the
same call again with `dry_run` left out. The `propagation_policy` is
`Background`. Without it, the Pods of an unmanaged Job can outlive the Job,
as the lab showed.

The UID precondition stops the delete when the Job at that name is not the
one the script read. The server answers 409 Conflict and deletes nothing.

### Least-privilege Role

The cleaner gets one Role in each namespace that carries its label. The
Role grants two verbs on one resource, and nothing else. This is a
fragment: the ServiceAccount and the RoleBinding go in their own manifests.

```yaml
# Role job-cleaner, in one labelled namespace (rules only)
rules:
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["list", "delete"]
```

Check the identity before you run anything. Ask the server what the
ServiceAccount may do, in each namespace and for each verb:

```bash
WHO=system:serviceaccount:p08-08-ops:job-cleaner
for q in "list jobs -n p08-08-a" "delete jobs -n p08-08-a" "delete jobs -n p08-08-b" "delete jobs -n p08-08-other" "delete jobs -n p08-08-ops" "create jobs -n p08-08-a" "delete pods -n p08-08-a" "get secrets -n p08-08-a" "list namespaces"; do printf '%-34s ' "$q"; kubectl auth can-i $q --as=$WHO 2>/dev/null; done
```

<!-- gate: output -->

```
list jobs -n p08-08-a              yes
delete jobs -n p08-08-a            yes
delete jobs -n p08-08-b            yes
delete jobs -n p08-08-other        no
delete jobs -n p08-08-ops          no
create jobs -n p08-08-a            no
delete pods -n p08-08-a            no
get secrets -n p08-08-a            no
list namespaces                    yes
```

`kubectl auth can-i --as` needs the impersonation permission, so run it
with an admin identity. The answers above come from the lab. Any `yes`
for a verb you did not grant is a finding.

### Checklist

1. Strict mode is on, and its holes are known: errexit does not stop a
   failure inside an `if` test, an `&&` list, a `!`, or inside a command
   substitution without `inherit_errexit`.
2. Every destructive step sits behind the gate.
3. A rerun is a no-op. The second run changes nothing and says so.
4. Temporary files are removed by a trap on EXIT.
5. Downloads are pinned to a version, and the checksum or commit is checked
   before the file runs.
6. The server-side dry run goes first, and the real call follows it.
7. The Role is least-privilege: only the verbs and resources the job needs,
   in only the namespaces that carry the label.
8. Each action writes one log line.
9. The exit status says failure when any action fails or is refused.
10. Every delete carries a UID precondition and the `Background`
    propagation policy.

## Test your understanding

<details markdown="1">
<summary>1. Which set -e cases print went-on? Why is the if case odd? </summary>

Five cases print `went-on`: the function called inside an `if`, the `&&`
list, the pipeline without `pipefail`, the substitution in an argument, and
`local v=$(false)`. The other four stop the script. The `if` case is the
odd one because it hides more than one failure. The shell ignores errexit
for everything that runs inside the test, so the function carried on past its
own `false`, printed `went-on`, returned success, and the `if` took its
`passed` branch. Nothing in the output says a command failed. The other four
cases that print `went-on` each ignore one failure, and the `if` case
ignores every failure in the function.

</details>

<details markdown="1">
<summary>2. Why does local v=$(cmd) hide a failure? What is the fix?</summary>

`local` is a command of its own, and its exit status is zero when it
declares the variable. The status of `$(cmd)` is thrown away, so errexit
never sees the failure. The fix is to declare and assign separately, as in
`local v; v=$(cmd)`. The lab's last case shows the bare assignment stopping
the script. shellcheck reports this as SC2155. See the
[SC2155 wiki page](https://www.shellcheck.net/wiki/SC2155).

</details>

<details markdown="1">
<summary>3. Security: why is the dry run in the delete body? </summary>

When a DELETE request has a body, the API server decodes the DeleteOptions
from the body and does not read the query parameters. The Python client
sends `dry_run` as a query parameter, so `?dryRun=All` next to a body is
ignored and the delete happens. The lab sent the same kind of delete twice.
The keyword form deleted `trap-1`, and the form with `dry_run` in the body
kept `trap-2`:

<!-- gate: output -->

```
job.batch/trap-2
```

That is the only line left, so the keyword call deleted its Job. A dry run
that deletes is worse than none, because the reviewer trusted it. Put the
dry run in the body, and check the result with a test that reads the object
back. The source is the
[delete handler in the API server][ref-12].

</details>

<details markdown="1">
<summary>4. What does a 409 from apply mean, against a stale 409? </summary>

A 409 from apply is an ownership decision. Another field manager owns the
field, here `hand-edit`, and the server refuses the apply and changes
nothing. The script's own message was `conflict: .data.log_level: conflict
with "hand-edit"`, and it exited 1. Sending the same apply again fails the
same way. The choices are to force the field back, on purpose, or to drop
the field from the request. The lab forced it once and recorded who owns
the field afterwards. See the
[server-side apply conflicts page][ref-09].

A 409 from a stale update means the object changed after the client read
it. The client should read the object again, work out the change again and
send it again. Retrying with the same old version fails again. Neither 409
is a reason to force the write.

</details>

<details markdown="1">
<summary>5. Security: what can the cleaner still delete wrongly?</summary>

The Role has no state or label check, so it allows deleting any Job in
p08-08-a. That includes `keep-1`, which carries the keep label, and
`running-1`, which is still active. The cleaner's code keeps those two,
because it skips labelled Jobs and Jobs that are not complete. RBAC cannot
express either rule, so the code is the only control on them.

The limits that apply: the Role cannot delete Pods or read Secrets (the
`can-i` answers show both `no`), and it cannot create or update Jobs. It
exists only in namespaces that carry the label. The script filters by label,
state and age. The first CronJob run is a dry run, by procedure, because
the script runs whatever mode it is given. Each action is logged. The UID
precondition keeps a delete from hitting a recreated Job, and Background
propagation keeps the Pods from being orphaned. A reviewer should
still check the Role against the code, because the Role is the only control
the server enforces.

</details>

<details markdown="1">
<summary>6. Why did moto return seven volumes, and so what?</summary>

The lab asked for `describe_volumes(MaxResults=3)`. moto answered with all
seven volumes in one response and no `NextToken`. The real EC2 API pages
its answers, so moto shows the shape of the API, not how AWS behaves. The
same moto build paged the S3 listing correctly, which is why the check
passed there. A test that proves paging against moto alone proves nothing
about AWS. Write such a test against a stub that returns a `NextToken`, and
check the real behaviour on a real account before you rely on it. See the
[DescribeVolumes reference][ec2-dv].

</details>

<details markdown="1">
<summary>7. Security: why is the refused Job a good outcome?</summary>

The label is what made the cleaner visit p08-08-other. A label selects a
namespace; it does not grant access. The Role in that namespace does not
exist, so the API refused the list with a 403 and the script logged
`refused`. The script then exited non-zero, so the Job went to `Failed`,
and anyone who watches Jobs sees it. `old-4`, the Job the cleaner must not
touch, survived. The three controls worked together: the label chose the
namespace, the Role decided what the cleaner may do there, and the exit
status made the refusal visible. A silent skip would have hidden the same
change.

</details>

## Further reading

- [GNU bash manual: The Set Builtin][set],
  for errexit, pipefail and the nine cases in the lab.
- [GNU bash manual: The Shopt Builtin][shopt],
  for `inherit_errexit`.
- [shellcheck wiki: SC2086](https://www.shellcheck.net/wiki/SC2086),
  [SC2155](https://www.shellcheck.net/wiki/SC2155) and
  [SC2115](https://www.shellcheck.net/wiki/SC2115).
- [bats-core v1.14.0 release][l03]
  and the [bats-core writing tests guide][l04].
- [Kubernetes API concepts][api-concepts],
  for chunked lists and dry-run.
- [Server-side apply][ref-08],
  for field managers and conflicts.
- [API Priority and Fairness][ref-06],
  for the 429 responses a retry must handle.
- [RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/),
  for `resourceNames` and the limits on `deletecollection`.
- [Jobs: clean up finished jobs automatically][job-clean],
  for the default orphaning of Pods.
- [Garbage collection][l05],
  for background cascading deletion.
- [CronJobs][l06],
  for `concurrencyPolicy: Forbid`.
- [DeleteOptions][l07],
  for `propagationPolicy` and `preconditions`.
- [kubectl auth can-i][can-i],
  for checking an identity with `--as`.
- [kubernetes Python client README][ref-01]
  and its [changelog][ref-02].
- [boto3 retries guide][boto3-retries],
  for standard mode and the codes it retries.
- [moto getting started][moto-start]
  and the [moto FAQ](https://docs.getmoto.org/en/latest/docs/faq.html).
- [S3 ListObjectsV2][s3-list]
  and [S3 PutObjectTagging][s3-put-tag].

[ref-01]: https://github.com/kubernetes-client/python/blob/v37.0.3/README.md
[ref-02]: https://github.com/kubernetes-client/python/blob/v37.0.3/CHANGELOG.md
[ref-03]: ../11-advanced-production-patterns/14-controller-engineering-and-testing.md
[ref-04]: ../00-foundations/04-control-plane-deep-dive.md#pages-and-continue-tokens
[ref-05]: https://kubernetes.io/docs/reference/using-api/api-concepts/#retrieving-large-results-sets-in-chunks
[ref-06]: https://kubernetes.io/docs/concepts/cluster-administration/flow-control/
[ref-07]: ../11-advanced-production-patterns/14-controller-engineering-and-testing.md#conflicts-read-the-latest-version-retry-on-409
[ref-08]: https://kubernetes.io/docs/reference/using-api/server-side-apply/
[ref-09]: https://kubernetes.io/docs/reference/using-api/server-side-apply/#conflicts
[ref-10]: ../00-foundations/06-declarative-api-model.md#two-managers-one-field
[ref-11]: https://kubernetes.io/docs/reference/using-api/api-concepts/#dry-run
[ref-12]: https://github.com/kubernetes/kubernetes/blob/v1.37.2/staging/src/k8s.io/apiserver/pkg/endpoints/handlers/delete.go#L95-L125
[ref-13]: https://kubernetes.io/docs/reference/using-api/api-concepts/#dry-run-authorization
[ref-14]: ../examples/ops-scripts/python/kube_ops.py
[moto-start]: https://docs.getmoto.org/en/latest/docs/getting_started.html
[moto-faq]: https://docs.getmoto.org/en/latest/docs/faq.html
[ec2-dv]: https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_DescribeVolumes.html
[s3-put-tag]: https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutObjectTagging.html
[s3-list]: https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html
[boto3-retries]: https://docs.aws.amazon.com/boto3/latest/guide/retries.html
[rbac-names]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/#referring-to-resources
[can-i]: https://kubernetes.io/docs/reference/kubectl/generated/kubectl_auth/kubectl_auth_can-i/
[cron-concurrency]: https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/#concurrency-policy
[gc-bg]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/#background-cascading-deletion
[job-clean]: https://kubernetes.io/docs/concepts/workloads/controllers/job/#clean-up-finished-jobs-automatically
[api-concepts]: https://kubernetes.io/docs/reference/using-api/api-concepts/
[shopt]: https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html
[set]: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html
[exit]: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html
[15-11]: ../15-day-to-day-production-ops/11-day-to-day-production-ops.md
[s3-lifecycle]: https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lifecycle-mgmt.html
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[l01]: https://github.com/koalaman/shellcheck/releases/tag/v0.12.0
[l02]: https://api.github.com/repos/koalaman/shellcheck/releases/tags/v0.12.0
[l03]: https://github.com/bats-core/bats-core/releases/tag/v1.14.0
[l04]: https://bats-core.readthedocs.io/en/stable/writing-tests.html
[l05]: https://kubernetes.io/docs/concepts/architecture/garbage-collection/
[l06]: https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/
[l07]: https://kubernetes.io/docs/reference/kubernetes-api/common-definitions/delete-options/
[botocore-client]: https://github.com/boto/botocore/blob/1.45.5/botocore/client.py#L1113-L1123
[botocore-endpoint]: https://github.com/boto/botocore/blob/1.45.5/botocore/endpoint.py#L282-L375
