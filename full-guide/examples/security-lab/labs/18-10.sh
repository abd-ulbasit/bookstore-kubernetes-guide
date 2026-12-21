#!/usr/bin/env bash
# Chapter 18.10: secrets practice, the developer side and leak response.
# Tier A (kind). The workflow input is cluster=kind every run.
#
# What it shows, in two halves.
#
# Parts 1 to 5 need no cluster, only git, Docker and the tools it downloads:
#   part 1  the tools, each pinned and checked against a published SHA-256.
#   part 2  a legacy repository that already holds credentials. A gitleaks
#           baseline and a detect-secrets baseline let a scanner be adopted
#           without a red build on day one, and still fail on a new secret.
#   part 3  the layers that back each other up: a pre-commit hook that
#           --no-verify skips, then a server-side pre-receive hook (a local
#           stand-in for GitHub push protection) that refuses the push.
#   part 4  a scheduled full-history sweep: the workflow file, checked by
#           actionlint, and the command it runs on a repository whose last
#           commit deleted two credentials.
#   part 5  BuildKit build secrets (RUN --mount=type=secret): the same token
#           passed as a build argument and as a secret mount, compared with
#           docker history and a scan of every layer.
#
# Parts 6 to 10 run only against a kind cluster you own: the kubectl context
# must start with kind-. They create three namespaces named p18-10-*, each
# labelled restricted, plus one Helm release in one of them:
#   part 7  a leak runbook on a leaked ServiceAccount token: is it live, what
#           can it reach, revoke at the source, rewrite history with
#           git filter-repo, and what the rewrite cannot reach. Then rotate
#           the Secret the token could read, and watch which consumers pick
#           it up.
#   part 8  where a secret leaks in kubectl describe, get -o yaml and logs,
#           and a scan of those outputs.
#   part 9  Reloader against a plain rollout restart.
#   part 10 a secret inventory built from the cluster.
#
# What it downloads, each at a pinned release and checked against the
# SHA-256 that release publishes (or that PyPI publishes for the file):
# gitleaks, actionlint, the Reloader chart, and from PyPI detect-secrets and
# git-filter-repo with their dependencies in pip's hash-checking mode. Images:
# busybox and Reloader, both pinned by digest.
#
# What it creates: a temporary directory, two local images named p18-10/*
# (removed on exit), and in the cluster the namespaces p18-10-leak,
# p18-10-app and p18-10-reloader, with everything in them. A kind node is a
# container on the machine that runs kind. The credentials in the lab are
# fakes assembled at run time, and the one real credential is a ServiceAccount
# token of the kind cluster, which the script deletes. Nothing reaches a cloud
# account and nothing is pushed to a real remote: the "server" is a bare
# repository in the temporary directory.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

STEP=0
step() { STEP=$((STEP + 1)); echo "## step $STEP: $*"; }
FAILS=0
# chk LABEL COMMAND: print whether the command succeeds, and count a failure.
chk() {
  if eval "$2" >/dev/null 2>&1; then echo "check ok: $1"; else echo "CHECK FAILED: $1"; FAILS=$((FAILS + 1)); fi
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/bookstore/ci/fixtures/make-history.sh" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

# Pinned tools and images. Every digest below is the one the release or the
# registry publishes.
GITLEAKS_V=8.30.1
ACTIONLINT_V=1.7.12
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    GITLEAKS_FILE=gitleaks_${GITLEAKS_V}_linux_x64.tar.gz
    GITLEAKS_SHA=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
    ACTIONLINT_FILE=actionlint_${ACTIONLINT_V}_linux_amd64.tar.gz
    ACTIONLINT_SHA=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8 ;;
  *) echo "this lab pins tools for Linux on x86-64 only" >&2; exit 2 ;;
esac
CHART_V=2.2.21
CHART_SHA=b2582810fd6b0e663d6a15097cde8f4e2c9208da759f1a09352ed077284489e4
RELOADER_DIGEST=sha256:db8b1818f5da373ab85c05b30220fcae80a9ac0532052e6d68a6a5999111f18f   # ghcr.io/stakater/reloader:v1.4.25
BUSYBOX=busybox@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4   # busybox:1.38

# Git must not read or write the host's configuration, and every commit in the
# lab is made by the same fixed identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid
export GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=init.defaultBranch GIT_CONFIG_VALUE_0=main GIT_CONFIG_KEY_1=commit.gpgsign GIT_CONFIG_VALUE_1=false

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$work/venv/bin:$PATH"
have_cluster=0
NS="p18-10-leak p18-10-app p18-10-reloader"

cleanup() {
  cd /
  if [ "$have_cluster" = 1 ]; then
    helm uninstall reloader --namespace p18-10-reloader >/dev/null 2>&1
    kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  docker rmi -f p18-10/bad:lab p18-10/good:lab >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# Hide the lab value when the transcript shows an output line that holds it.
mask() { sed -E 's/demo-secret-[a-z0-9]{16}/demo-secret-<16 characters>/g'; }

# Fakes, assembled at run time so that no file in the guide holds one. The
# first is shaped like a GitHub personal access token and belongs to no account.
# The second has a shape of the lab's own, which a custom gitleaks rule matches.
fake_pat() { printf 'ghp_%s' "$(printf "$1%.0s" 1 2 3 4 5 6 7 8 9 | cut -c1-36)"; }
fake_lab() { printf 'demo-secret-%s' "$(printf "$1%.0s" 1 2 3 4 5 6 7 8 | cut -c1-16)"; }
fp() { printf %s "$1" | sha256sum | cut -c1-8; }
# Drop the temporary directory from a line, so the transcript shows relative names.
scrub() { sed "s#$work/##g"; }
# dlog NAMESPACE NAME: the last log line of the newest pod of a Deployment, so a pod
# that is still terminating after a rollout is not read by mistake.
dlog() {
  local p
  p=$(kubectl -n "$1" get pods -l "app.kubernetes.io/name=$2" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1)
  [ -n "$p" ] && kubectl -n "$1" logs "$p" --tail=1 2>/dev/null
}
# wait_log NAMESPACE NAME TEXT TRIES SECONDS: wait until that last log line holds TEXT.
wait_log() { local i; for i in $(seq 1 "$4"); do dlog "$1" "$2" | grep -q "$3" && return 0; sleep "$5"; done; return 1; }

echo '## part 1: tools, pinned and verified'

step 'versions of what the runner already has'
run <<'CMD'
git --version
jq --version
python3 --version
docker version --format 'docker server {{.Server.Version}}'
CMD

step 'download gitleaks and check it against the SHA-256 the release publishes'
run <<CMD
curl -sSfL -o "$GITLEAKS_FILE" "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_V}/$GITLEAKS_FILE"
echo "$GITLEAKS_SHA  $GITLEAKS_FILE" | sha256sum -c &&
tar -xzf "$GITLEAKS_FILE" -C bin gitleaks &&
gitleaks version
CMD
# The unpacking and the first run in the block above happen only if the check
# before them passes (the && chain). This silent gate stops the lab, and
# removes the archive, if it is not the pinned one.
echo "$GITLEAKS_SHA  $GITLEAKS_FILE" | sha256sum -c - >/dev/null 2>&1 \
  || { rm -f "$GITLEAKS_FILE" bin/gitleaks; echo "$GITLEAKS_FILE does not match its pinned SHA-256; stopping" >&2; exit 1; }

step 'download actionlint and check it the same way'
run <<CMD
curl -sSfL -o "$ACTIONLINT_FILE" "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_V}/$ACTIONLINT_FILE"
echo "$ACTIONLINT_SHA  $ACTIONLINT_FILE" | sha256sum -c &&
tar -xzf "$ACTIONLINT_FILE" -C bin actionlint &&
actionlint -version | head -1
CMD
echo "$ACTIONLINT_SHA  $ACTIONLINT_FILE" | sha256sum -c - >/dev/null 2>&1 \
  || { rm -f "$ACTIONLINT_FILE" bin/actionlint; echo "$ACTIONLINT_FILE does not match its pinned SHA-256; stopping" >&2; exit 1; }

# detect-secrets and git-filter-repo come from PyPI. pip in hash-checking mode
# refuses any file whose SHA-256 is not listed, and the listed hashes are the
# ones PyPI publishes for the wheels (pure Python, or manylinux x86-64).
cat >requirements.txt <<'REQ'
detect-secrets==1.5.0 \
    --hash=sha256:e24e7b9b5a35048c313e983f76c4bd09dad89f045ff059e354f9943bf45aa060
git-filter-repo==2.47.0 \
    --hash=sha256:2cd04929b9024e83e65db571cbe36aec65ead0cb5f9ec5abe42158654af5ad83
pyyaml==6.0.4 \
    --hash=sha256:15c52bb238a15bb4fd7e6342a5ac71d594507667c7fe0e5a5abbc0f6875d1e91 \
    --hash=sha256:50588147ab2c6a59b5f990a4905db80899a6c2bd197e046a6201f1e67587e794 \
    --hash=sha256:622aa875fa6533f25fedcffe23079357d65a690d462200afed5d8e9d0e01ebee \
    --hash=sha256:88a089e6424a8a256321270620d5a4328ad5227fb2061b07d33f596894336914 \
    --hash=sha256:93bfb2459195406a518e2f487a9bbf01df240175f31e06f5a252ac6734c7bbf0 \
    --hash=sha256:c57e40928738c4a202852759f9e1ee2c7063429a9469ee1ac15651bbf7d69963 \
    --hash=sha256:c604dc2613c417130479cdd6e55c2faa691b6365aa82b3dafddfcecc2eaf1ac7 \
    --hash=sha256:e956541cc7a3fff2bb5b17aeb6c5bb42c86c8e6dafb5ebdd41a05e72e702076b
requests==2.34.2 \
    --hash=sha256:2a0d60c172f83ac6ab31e4554906c0f3b3588d37b5cb939b1c061f4907e278e0
urllib3==2.8.0 \
    --hash=sha256:0cf3cae568d36aa9576b28dfb35f11328f1cb974ca7647d9475ebb86c75ac6e3
idna==3.21 \
    --hash=sha256:387ab0bbea1ee7a196ea5b24eb007bad0242cc3127fe96713939942bc9e720d7
charset-normalizer==3.5.3 \
    --hash=sha256:26c6ad87bb79628954b52f8f7b9e18ab5cd9667546712ded9689fb7677e630d6 \
    --hash=sha256:2a6f937e0b70133d1f826d0a253331b6fe1a4c874808cc12e16f2fb8177042f4 \
    --hash=sha256:39229c222445415db07a0be4dff8ad1addc3126644d7aa72d73f1575b637d69e \
    --hash=sha256:656b9744bac4493561d28b56d7d646afd7a8471254ef7004d849aa8368020037 \
    --hash=sha256:7a7e5bb8974842ad747d4a2b9fb928f84c3cdbe2c2fd7e405197fc1a1badaeaa \
    --hash=sha256:96e268b0cbda016ac519513294fcd17032264085b600abaac58b93049477e132 \
    --hash=sha256:b6dad86d938104f9d43404029e5fc8392f82762d171933be4f192a6008bffa53 \
    --hash=sha256:da606e3015dbd4b9a31c0468898a0c4c998846197ddfda78308821dc8c9e9be3 \
    --hash=sha256:e5e4785d8a0adeadfbdf75f4efc357911842674651cbafd7e97f69b11ec3cbc6 \
    --hash=sha256:ee9de080e8d6221bbe4ba2667367b1cee0f47a53f60ffc5e431b698cd2f2b214 \
    --hash=sha256:ef8b925f2b331a1f17d6fb32625e09fd571cf41844f578379f934dab0067cf0d
certifi==2026.11.20 \
    --hash=sha256:7422df25243767b9877031a2248cb14d09ddac9beee846f4cef3d5c9191d488f
REQ

step 'install detect-secrets and git-filter-repo in a virtual environment, in hash-checking mode'
run <<'CMD'
python3 -m venv venv && venv/bin/pip install --quiet --require-hashes --no-deps -r requirements.txt && echo "pip exit=0"
detect-secrets --version
git filter-repo --version
CMD

echo '## part 2: a legacy repository, adopted without a red build'

# make_legacy DIR: one commit holding a GitHub-shaped token and a password.
make_legacy() {
  rm -rf "$1" && mkdir -p "$1" && git -C "$1" init -q
  printf 'GITHUB_TOKEN = "%s"\nDB_PASSWORD = "correct-horse-battery-staple"\n' "$(fake_pat NOTAREALTOKEN)" >"$1/settings.py"
  echo "A service that was written before anyone scanned it." >"$1/README"
  git -C "$1" add -A && git -C "$1" commit -q -m "the legacy service, credentials and all"
}

# glsum ARGS: run gitleaks with those arguments, print one line per finding
# (rule, file and line, never the match or the author) and keep gitleaks' exit code.
cat >bin/glsum <<'SUM'
#!/bin/sh
rep=$(mktemp)
gitleaks "$@" --no-banner --no-color --log-level error --redact --report-format json --report-path "$rep"
rc=$?
jq -r '.[]? | "  \(.RuleID) \(.File):\(.StartLine)"' "$rep" 2>/dev/null
rm -f "$rep"
exit $rc
SUM
chmod +x bin/glsum

make_legacy legacy

step 'adopting a scanner on the legacy repository: the first run is red'
run <<'CMD'
(cd legacy && glsum dir .; echo "exit=$?")
CMD

step 'a gitleaks baseline: record today'"'"'s findings, redacted, and commit the file'
run <<'CMD'
(cd legacy && gitleaks git . --no-banner --no-color --log-level error --redact --report-format json --report-path .gitleaks-baseline.json --exit-code 0; jq -r 'length | "findings in the baseline: \(.)"' .gitleaks-baseline.json; grep -c REDACTED .gitleaks-baseline.json | sed 's/^/REDACTED markers in the file: /'; git add .gitleaks-baseline.json && git commit -q -m "adopt gitleaks: baseline of the existing findings" && git log --format=%s -1)
CMD

step 'the same scan against the baseline passes'
run <<'CMD'
(cd legacy && glsum git . --baseline-path .gitleaks-baseline.json; echo "exit=$?")
CMD

step 'deliberate: a new commit adds a new token, and only that one fails'
run <<'CMD'
(cd legacy && printf 'STRIPE_STYLE = "%s"\n' "$(fake_pat BRANDNEWTOKEN)" > payments.py && git add payments.py && git commit -q -m "add payments" && glsum git . --baseline-path .gitleaks-baseline.json; echo "exit=$?")
CMD

make_legacy legacy-ds

step 'a detect-secrets baseline of the same kind of repository'
run <<'CMD'
(cd legacy-ds && detect-secrets scan > .secrets.baseline; jq -c '{version: .version, plugins: (.plugins_used | length), files: (.results | keys), types: [.results[][] | .type]}' .secrets.baseline; jq -r '.results[][] | keys | join(",")' .secrets.baseline | sort -u | sed 's/^/fields of one result: /')
CMD

step 'the hook, run on every tracked file with the baseline, passes'
run <<'CMD'
(cd legacy-ds && git add .secrets.baseline && git commit -q -m "adopt detect-secrets: baseline" && detect-secrets-hook --baseline .secrets.baseline $(git ls-files); echo "exit=$?")
CMD

step 'deliberate: a staged file with a new secret fails the hook'
run <<'CMD'
(cd legacy-ds && printf 'API_SECRET = "%s"\n' "$(fake_pat ANOTHERFAKETOKEN)" > new_client.py && git add new_client.py && detect-secrets-hook --baseline .secrets.baseline $(git diff --staged --name-only); echo "exit=$?")
CMD

step 'an inline allowlist comment, for one line that is not a secret'
run <<'CMD'
(cd legacy-ds && printf 'EXAMPLE_PASSWORD = "not-a-real-password-just-docs"  # pragma: allowlist secret\n' > docs_example.py && detect-secrets-hook docs_example.py; echo "exit=$?")
CMD

echo '## part 3: layers that back each other up'

mkdir layers && cd layers || exit 1
git init -q app && cd app || exit 1
echo "a clean service" > README
git add README && git commit -q -m "first commit"
cd "$work" || exit 1

# A pre-commit hook that runs gitleaks on the staged changes.
cat >layers/app/.git/hooks/pre-commit <<'HOOK'
#!/bin/sh
echo "pre-commit: scanning the staged changes"
exec glsum git --pre-commit --staged .
HOOK
chmod +x layers/app/.git/hooks/pre-commit

# The server side: a bare repository whose pre-receive hook scans what is pushed.
git init -q --bare layers/origin.git
cat >layers/origin.git/hooks/pre-receive <<'HOOK'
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
HOOK
chmod +x layers/origin.git/hooks/pre-receive
git -C layers/app remote add origin "$work/layers/origin.git"

step 'the three small scripts: the scan summary, the client-side hook, the server-side hook'
run <<'CMD'
cat bin/glsum layers/app/.git/hooks/pre-commit layers/origin.git/hooks/pre-receive
CMD

step 'the hook stops a staged token'
run <<'CMD'
(cd layers/app && printf 'port=8080\n' > app.conf && printf 'TOKEN=%s\n' "$(fake_pat HOOKDEMOTOKEN)" > leak.env && git add app.conf leak.env && git commit -m "add config"; echo "exit=$?")
CMD

step 'deliberate: git commit --no-verify skips the hook, and the commit lands'
run <<'CMD'
(cd layers/app && git commit --no-verify -q -m "add config" && git log --format='%h %s' -1)
CMD


step 'deliberate: the server-side hook refuses the push that the client-side hook let through'
run <<'CMD'
(cd layers/app && git push origin main 2>&1 | scrub | sed 's/^remote: //; s/ *$//' | grep -v '^$'; echo "pushed? $(git -C "$work/layers/origin.git" rev-parse --verify -q refs/heads/main >/dev/null && echo yes || echo no)")
CMD

step 'remove the secret from the commit and push again'
run <<'CMD'
(cd layers/app && git rm -q --cached leak.env && rm leak.env && git commit -q --amend -m "add config, without the token" && git push origin main 2>&1 | scrub | sed 's/^remote: //; s/ *$//' | grep -v '^$'; echo "pushed? $(git -C "$work/layers/origin.git" rev-parse --verify -q refs/heads/main >/dev/null && echo yes || echo no)")
CMD

echo '## part 4: a scheduled full-history sweep'

mkdir -p sweep/.github/workflows
cat >sweep/.github/workflows/secret-sweep.yml <<'YAML'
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
YAML

step 'the workflow, then actionlint reads it'
run <<'CMD'
cat sweep/.github/workflows/secret-sweep.yml
(cd sweep && actionlint -color=false .github/workflows/secret-sweep.yml; echo "exit=$?")
CMD

step 'the repository the 07.03 secrets stage builds: clean on disk, a token in history'
run <<'CMD'
bash "$REPO/full-guide/examples/bookstore/ci/fixtures/make-history.sh" "$work/sweep/history-target"
(cd sweep/history-target && echo "files on disk:" && glsum dir .; echo "exit=$?")
CMD

step 'the sweep command, as the job runs it: every commit, SARIF out'
run <<'CMD'
(cd sweep/history-target && gitleaks git . --no-banner --no-color --log-level error --redact --report-format sarif --report-path "$work/gitleaks-sweep.sarif"; echo "exit=$?"; jq -r '.runs[0].results | "SARIF results: \(length)", (.[] | "  \(.ruleId) \(.locations[0].physicalLocation.artifactLocation.uri)")' "$work/gitleaks-sweep.sarif")
CMD

echo '## part 5: BuildKit build secrets'

# A lab-shaped secret that a custom rule can find, and the custom rule.
cat >demo.toml <<'TOML'
title = "lab rules"

[extend]
useDefault = true

[[rules]]
id = "lab-demo-secret"
description = "The lab's own credential shape"
regex = '''demo-secret-[a-z0-9]{16}'''
keywords = ["demo-secret-"]
TOML

mkdir build && cd build || exit 1
printf '%s' "$(fake_lab q7x2)" > token.txt
cat >Dockerfile.bad <<DOCKERFILE
FROM $BUSYBOX
ARG API_TOKEN
RUN echo "token has \${#API_TOKEN} characters" > /etc/build-note
DOCKERFILE
cat >Dockerfile.good <<DOCKERFILE
FROM $BUSYBOX
RUN --mount=type=secret,id=api_token \\
    echo "token has \$(wc -c < /run/secrets/api_token) bytes" > /etc/build-note
DOCKERFILE
cd "$work" || exit 1

step 'the lab rule and the two Dockerfiles, then the token as a build argument and as a secret mount'
run <<'CMD'
cat demo.toml build/Dockerfile.bad build/Dockerfile.good
(cd build && docker build -q -f Dockerfile.bad --build-arg API_TOKEN="$(cat token.txt)" -t p18-10/bad:lab . >/dev/null && echo "bad image built")
(cd build && docker build -q -f Dockerfile.good --secret id=api_token,src=token.txt -t p18-10/good:lab . >/dev/null && echo "good image built")
CMD

step 'docker history: how many instruction lines hold the token'
run <<'CMD'
for img in bad good; do printf '%s: ' "$img"; docker history --no-trunc --format '{{.CreatedBy}}' "p18-10/$img:lab" | grep -c -F -- "$(cat build/token.txt)"; done
CMD

step 'the line of the bad image that holds it, value hidden, and the line of the good image that replaces it'
run <<'CMD'
docker history --no-trunc --format '{{.CreatedBy}}' p18-10/bad:lab | grep -F -- "$(cat build/token.txt)" | mask | cut -c1-120
docker history --no-trunc --format '{{.CreatedBy}}' p18-10/good:lab | grep api_token | cut -c1-160
CMD

# Unpack every layer of an image, then count the files that hold the token.
unpack() {
  docker save "$1" -o "$2.tar" && mkdir -p "$2" && tar -xf "$2.tar" -C "$2" 2>/dev/null
  find "$2" -type f -size +0 | while read -r f; do mkdir "$f.d" && tar -xf "$f" -C "$f.d" 2>/dev/null; done
}
unpack p18-10/bad:lab bad-x
unpack p18-10/good:lab good-x

step 'the whole image, layer by layer: files that hold the token, and the lab rule on the same files'
run <<'CMD'
for img in bad good; do printf '%s: grep finds the token in %s file(s); gitleaks with the lab rule reports %s\n' "$img" "$(grep -rlF -- "$(cat build/token.txt)" "$img-x" 2>/dev/null | wc -l | tr -d ' ')" "$(glsum dir "$img-x" --config demo.toml | grep -c lab-demo-secret)"; done
CMD

step 'the good image holds no secret file at run time either'
run <<'CMD'
docker run --rm --user 65532 --read-only --cap-drop ALL --security-opt no-new-privileges "p18-10/good:lab" sh -c 'ls /run/secrets 2>&1; cat /etc/build-note'
CMD

chk 'the build argument is in the bad image history' 'docker history --no-trunc --format "{{.CreatedBy}}" p18-10/bad:lab | grep -q -F -- "$(cat build/token.txt)"'
chk 'the secret mount leaves the good image history clean' '! docker history --no-trunc --format "{{.CreatedBy}}" p18-10/good:lab | grep -q -F -- "$(cat build/token.txt)"'
chk 'no layer of the good image holds the token' '! grep -rqF -- "$(cat build/token.txt)" good-x'

echo
echo '## part 6: the cluster half runs only against a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "parts 6 to 10 refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
have_cluster=1

gone_wait() {
  local left i
  for i in $(seq 1 60); do
    left=$(kubectl get ns $NS --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" = 0 ] && return 0
    sleep 5
  done
  return 1
}

step 'no p18-10 namespace from an earlier run is left'
kubectl delete ns $NS --ignore-not-found --wait=false >/dev/null 2>&1
if gone_wait; then echo 'none left'; else echo 'a p18-10 namespace is still terminating after 300 seconds; rerun later' >&2; exit 2; fi
echo

for n in $NS; do
  cat >>namespaces.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $n
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
YAML
done
cat >>namespaces.yaml <<'YAML'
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
YAML

step 'three namespaces labelled restricted, and a default-deny policy in two of them'
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns $NS -L pod-security.kubernetes.io/enforce
CMD

# A consumer of the payments key, read from an environment variable, and one
# that reads it from a file. Each logs a fingerprint of the value, never the value.
cat >leak-workloads.yaml <<YAML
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
          image: $BUSYBOX # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "checkout fingerprint \$(printf %s "\$API_KEY" | sha256sum | cut -c1-8)"; sleep 5; done'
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
          image: $BUSYBOX # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "reporter fingerprint \$(sha256sum < /etc/payments/api-key | cut -c1-8)"; sleep 5; done'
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
YAML

KEY1=payments-key-one
KEY2=payments-key-two

echo '## part 7: a leaked credential, handled in order'

step 'a Secret that two workloads consume, then the workloads (a ServiceAccount token Secret is created with them)'
run <<'CMD'
kubectl -n p18-10-leak create secret generic payments-api-key --from-literal=api-key="$KEY1"
kubectl apply -f leak-workloads.yaml
kubectl -n p18-10-leak rollout status deploy/checkout --timeout=180s
kubectl -n p18-10-leak rollout status deploy/reporter --timeout=180s
CMD

# The "leaked" credential: the long-lived token of the deploy-bot ServiceAccount.
LEAKED=
for i in $(seq 1 30); do
  LEAKED=$(kubectl -n p18-10-leak get secret deploy-bot-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)
  [ -n "$LEAKED" ] && break
  sleep 1
done
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > ca.crt
# leaked ARGS: kubectl as whoever holds the leaked token, and nobody else.
leaked() { kubectl --kubeconfig=/dev/null --server="$SERVER" --certificate-authority="$work/ca.crt" --token="$LEAKED" "$@" 2>&1; }

# The repository the token leaked into: one commit adds it, the next deletes it.
git init -q deploy-repo
printf 'KUBE_TOKEN=%s\n' "$LEAKED" > deploy-repo/deploy.env
echo "deploy scripts" > deploy-repo/README
git -C deploy-repo add -A && git -C deploy-repo commit -q -m "add the deploy config"
git -C deploy-repo rm -q deploy.env && git -C deploy-repo commit -q -m "remove the token"
git clone -q --bare deploy-repo origin.git
git clone -q "file://$work/origin.git" fork

step 'the leak: the working tree is clean and the history is not'
run <<'CMD'
(cd deploy-repo && echo "files on disk:" && glsum dir . ; echo "exit=$?"; echo "history:" && glsum git .; echo "exit=$?")
CMD

step 'runbook 1: is it live? what can the holder of the token do?'
run <<'CMD'
leaked auth can-i --list -n p18-10-leak | grep -E 'Resources|secrets|pods'
CMD

step 'runbook 2: blast radius. The token reaches the other Secrets in its namespace, so their consumers are in scope too'
run <<'CMD'
leaked get secrets -n p18-10-leak -o name
kubectl get pods -n p18-10-leak -o json | jq -r --arg s payments-api-key '.items[] | select([.spec.containers[].env[]?.valueFrom.secretKeyRef.name, .spec.volumes[]?.secret.secretName] | index($s)) | "\($s) is read by \(.metadata.labels["app.kubernetes.io/name"])"' | sort
CMD

step 'runbook 3: revoke at the source. Delete the token Secret, then try the leaked token again'
run <<'CMD'
kubectl -n p18-10-leak delete secret deploy-bot-token
for i in $(seq 1 30); do out=$(leaked get secrets -n p18-10-leak -o name); case "$out" in *Unauthorized*) echo "refused after about $i attempt(s): $out"; break ;; esac; sleep 1; done
CMD
chk 'the leaked token is refused after the Secret is deleted' 'leaked get secrets -n p18-10-leak -o name | grep -q Unauthorized'

step 'runbook 4: the history rewrite. A fresh clone, then git filter-repo drops the file from every commit'
run <<'CMD'
git clone -q "file://$work/origin.git" rewrite
(cd rewrite && git filter-repo --sensitive-data-removal --invert-paths --path deploy.env 2>&1 | tr '\r' '\n' | grep -E 'You rewrote|NEXT STEPS|git push --force --mirror'; echo "history now:" && glsum git .; echo "exit=$?")
CMD

step 'runbook 4b: the other rewrite, when the file has to stay: replace the value in every commit'
run <<'CMD'
git clone -q "file://$work/origin.git" rewrite2
printf '%s==>***REMOVED***\n' "$LEAKED" > replace.txt
(cd rewrite2 && git filter-repo --replace-text ../replace.txt >/dev/null 2>&1; echo "filter-repo exit=$?"; echo "history now:" && glsum git .; echo "exit=$?"; git show "$(git rev-list --max-parents=0 HEAD):deploy.env"); rm -f replace.txt
CMD

step 'runbook 5: force-push the rewrite, then look at what it did not reach'
run <<'CMD'
old=$(git -C origin.git rev-list --all | tail -1)
(cd rewrite && git push -q --force --mirror origin 2>&1 | scrub | tail -2)
echo "scan of the server repository, every ref:"; (cd origin.git && glsum git .; echo "exit=$?")
echo "scan of a clone made before the rewrite:"; (cd fork && glsum git .; echo "exit=$?")
echo "old commit still stored on the server: $(git -C origin.git cat-file -t "$old" 2>&1)"
git -C origin.git reflog expire --expire=now --all && git -C origin.git gc -q --prune=now
echo "after a gc on the server: $(git -C origin.git cat-file -t "$old" 2>&1 | head -1)"
CMD

step 'runbook 6: rotate. A new token works, and the leaked one stays dead'
run <<'CMD'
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
CMD

step 'runbook 7: the Secret the token could read is rotated too. Which consumers notice?'
NEWFP=$(fp "$KEY2")
echo "fingerprint of the new value: $NEWFP"
echo
run <<'CMD'
kubectl -n p18-10-leak create secret generic payments-api-key --from-literal=api-key="$KEY2" --dry-run=client -o yaml | kubectl apply -f - 2>&1 | grep -v '^Warning'
t0=$(date +%s)
wait_log p18-10-leak reporter "$NEWFP" 60 5
echo "file consumer saw the new value after about $(( ($(date +%s) - t0) / 5 * 5 )) seconds"
dlog p18-10-leak reporter
dlog p18-10-leak checkout
CMD

step 'runbook 8: the environment-variable consumer needs a restart'
run <<'CMD'
kubectl -n p18-10-leak rollout restart deploy/checkout
kubectl -n p18-10-leak rollout status deploy/checkout --timeout=180s
wait_log p18-10-leak checkout "$NEWFP" 20 3
dlog p18-10-leak checkout
CMD
chk 'the file consumer logs the new fingerprint' 'dlog p18-10-leak reporter | grep -q "$NEWFP"'
chk 'the restarted env consumer logs the new fingerprint' 'dlog p18-10-leak checkout | grep -q "$NEWFP"'

echo '## part 8: where a secret leaks, and what reads it back'

LABVAL=$(fake_lab m4k9)
cat >leak-points.yaml <<YAML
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
      image: $BUSYBOX # busybox:1.38
      command: ["sh", "-c", "echo \"starting with password \$DB_PASSWORD\"; exec sleep 3600", "app"]
      args: ["--api-token=$LABVAL"]
      env:
        - name: DB_PASSWORD
          value: $LABVAL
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
      image: $BUSYBOX # busybox:1.38
      command: ["sh", "-c", "echo \"starting, password fingerprint \$(printf %s \"\$DB_PASSWORD\" | sha256sum | cut -c1-8)\"; exec sleep 3600"]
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
YAML

step 'two pods: one with the value written into the manifest, one reading it from a Secret'
run <<'CMD'
kubectl -n p18-10-app create secret generic db-credentials --from-literal=password="$LABVAL"
kubectl apply -f leak-points.yaml
kubectl -n p18-10-app wait --for=condition=Ready pod/leaky pod/safe --timeout=180s
CMD

step 'deliberate: kubectl describe on the pod with the value in the manifest'
run <<'CMD'
kubectl -n p18-10-app describe pod leaky | grep -E -A1 '^ +Args:|^ +DB_PASSWORD:' | mask
CMD

step 'the same command on the pod that reads a Secret, and on the Secret itself'
run <<'CMD'
kubectl -n p18-10-app describe pod safe | grep -E '^ +DB_PASSWORD:'
kubectl -n p18-10-app describe secret db-credentials | tail -3
CMD

step 'logs: what each pod wrote when it started'
run <<'CMD'
kubectl -n p18-10-app logs leaky | mask
kubectl -n p18-10-app logs safe
CMD

step 'scan what kubectl prints: describe, get -o yaml and logs, for both pods'
run <<'CMD'
for p in leaky safe; do
  for what in "describe pod $p" "get pod $p -o yaml" "logs $p"; do
    printf '%-6s kubectl %-22s findings: %s\n' "$p" "$what" "$(kubectl -n p18-10-app $what 2>&1 | glsum stdin --config demo.toml | grep -c .)"
  done
done
CMD

echo '## part 9: Reloader against a plain restart'

cat >reloader-values.yaml <<YAML
fullnameOverride: reloader
image:
  repository: ghcr.io/stakater/reloader
  tag: v1.4.25
  digest: $RELOADER_DIGEST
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
YAML
cat >reloader-netpol.yaml <<'YAML'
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
YAML

step 'download the Reloader chart and check it against the digest the chart repository publishes'
run <<CMD
curl -sSfL -o reloader-$CHART_V.tgz https://stakater.github.io/stakater-charts/reloader-$CHART_V.tgz
echo "$CHART_SHA  reloader-$CHART_V.tgz" | sha256sum -c
curl -sSfL https://stakater.github.io/stakater-charts/index.yaml | grep -c "digest: $CHART_SHA" | sed 's/^/index.yaml lists this digest times: /'
CMD
# Silent gate: the install below runs only on a chart that is the pinned digest
# and is the digest the repository index lists.
{ echo "$CHART_SHA  reloader-$CHART_V.tgz" | sha256sum -c - \
  && curl -sSfL https://stakater.github.io/stakater-charts/index.yaml | grep -q "digest: $CHART_SHA"; } >/dev/null 2>&1 \
  || { rm -f "reloader-$CHART_V.tgz"; echo "the Reloader chart does not match its pinned and published digest; stopping" >&2; exit 1; }

step 'install Reloader in its own restricted namespace, scoped to one namespace, image pinned by digest'
run <<CMD
cat reloader-values.yaml reloader-netpol.yaml
kubectl apply -f reloader-netpol.yaml
helm install reloader reloader-$CHART_V.tgz --namespace p18-10-reloader -f reloader-values.yaml --wait --timeout 180s 2>&1 | grep -E '^(NAME|STATUS)'
kubectl -n p18-10-reloader get deploy reloader -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n p18-10-app get role reloader-role -o jsonpath='{range .rules[*]}{.resources} {.verbs}{"\n"}{end}'
echo "ClusterRoles with reloader in the name: \$(kubectl get clusterrole -o name | grep -c reloader)"
CMD

for name in plain reloaded; do
  ann=""
  [ "$name" = reloaded ] && ann='  annotations:
    secret.reloader.stakater.com/reload: "rotate-demo"'
  cat >>rotate-demo.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $name
  namespace: p18-10-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $name
  namespace: p18-10-app
$ann
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: $name
  template:
    metadata:
      labels:
        app.kubernetes.io/name: $name
    spec:
      serviceAccountName: $name
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX # busybox:1.38
          command: ["sh", "-c"]
          args:
            - 'while true; do echo "$name fingerprint \$(printf %s "\$API_KEY" | sha256sum | cut -c1-8)"; sleep 5; done'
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
YAML
done

step 'two Deployments read the same Secret as an environment variable; only one carries the Reloader annotation'
run <<'CMD'
kubectl -n p18-10-app create secret generic rotate-demo --from-literal=api-key="$KEY1"
kubectl apply -f rotate-demo.yaml
kubectl -n p18-10-app rollout status deploy/plain --timeout=180s
kubectl -n p18-10-app rollout status deploy/reloaded --timeout=180s
kubectl -n p18-10-app get deploy reloaded -o jsonpath='{.metadata.annotations.secret\.reloader\.stakater\.com/reload}{"\n"}'
CMD

step 'rotate the Secret and wait for Reloader'
NEWFP=$(fp "$KEY2")
echo "fingerprint of the new value: $NEWFP"
echo
run <<'CMD'
kubectl -n p18-10-app create secret generic rotate-demo --from-literal=api-key="$KEY2" --dry-run=client -o yaml | kubectl apply -f - 2>&1 | grep -v '^Warning'
t0=$(date +%s)
wait_log p18-10-app reloaded "$NEWFP" 40 3
echo "annotated Deployment logs the new fingerprint after about $(( ($(date +%s) - t0) / 3 * 3 )) seconds"
dlog p18-10-app reloaded
dlog p18-10-app plain
echo "ReplicaSets: reloaded $(kubectl -n p18-10-app get rs -l app.kubernetes.io/name=reloaded --no-headers | wc -l | tr -d ' '), plain $(kubectl -n p18-10-app get rs -l app.kubernetes.io/name=plain --no-headers | wc -l | tr -d ' ')"
kubectl -n p18-10-reloader logs deploy/reloader 2>&1 | grep -i 'rotate-demo' | tail -2 | cut -c1-220
CMD
chk 'Reloader rolled the annotated Deployment' 'dlog p18-10-app reloaded | grep -q "$NEWFP"'
chk 'the unannotated Deployment still runs the old value' '! dlog p18-10-app plain | grep -q "$NEWFP"'

step 'the plain Deployment needs a restart, which is the other way to do it'
run <<'CMD'
kubectl -n p18-10-app rollout restart deploy/plain
kubectl -n p18-10-app rollout status deploy/plain --timeout=180s
wait_log p18-10-app plain "$NEWFP" 20 3
dlog p18-10-app plain
CMD
chk 'the restarted plain Deployment logs the new fingerprint' 'dlog p18-10-app plain | grep -q "$NEWFP"'

echo '## part 10: a secret inventory, built from the cluster'

step 'every Secret in the lab namespaces: type, number of keys, and who reads each one'
run <<'CMD'
kubectl get pods -A -o json > pods.json
kubectl get secrets -A -o json | jq -r --slurpfile pods pods.json '
  .items[] | select(.metadata.namespace | startswith("p18-10-")) | select(.type | startswith("helm.sh/") | not)
  | . as $s
  | ([$pods[0].items[] | select(.metadata.namespace == $s.metadata.namespace)
      | select([.spec.containers[].env[]?.valueFrom.secretKeyRef.name, .spec.volumes[]?.secret.secretName] | index($s.metadata.name))
      | .metadata.labels["app.kubernetes.io/name"]] | unique | join(",")) as $readers
  | [.metadata.namespace, .metadata.name, .type, ((.data | length | tostring) + " key(s)"), (if $readers == "" then "(no pod)" else $readers end)] | @tsv' | sort | column -t -s "$(printf '\t')"
CMD

step 'clean up what this run created'
run <<'CMD'
helm uninstall reloader --namespace p18-10-reloader
kubectl delete ns $NS --ignore-not-found --wait=false
docker rmi -f p18-10/bad:lab p18-10/good:lab >/dev/null && echo 'both images removed'
CMD
have_cluster=0

echo "checks failed: $FAILS"
[ "$FAILS" = 0 ]
