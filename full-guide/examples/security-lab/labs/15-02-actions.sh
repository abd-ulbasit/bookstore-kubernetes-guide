#!/usr/bin/env bash
# Chapter 15.02, extension: a composite action, concurrency, and release notes
# tied to a digest. Tier A. The lab needs no cluster, so it runs with
# cluster=none and never calls kubectl or docker.
#
# What it shows, in order:
#   1. act, zizmor and git-cliff, downloaded at pinned releases and checked
#      against the SHA-256 (act, zizmor) or SHA-512 (git-cliff) each release
#      publishes.
#   2. The composite action ci/actions/go-ci of the Bookstore Platform tree in
#      a copy of a service repository, and the workflow that calls it. zizmor
#      reads both and reports nothing.
#   3. DELIBERATE: the same action with an input written straight into run:.
#      zizmor flags it as a template injection.
#   4. act runs the caller, so the composite action runs for real: Go is set up
#      from the module's go.mod, then vet and test pass on the catalog service.
#   5. act ignores `concurrency`: two runs of a workflow whose group would
#      cancel the older one both finish. Only a GitHub runner cancels the older
#      run; that is shown by .github/workflows/lab-15-02-runner-side.yml, which
#      is dispatched by hand, not by this script.
#   6. git-cliff builds release notes from a history of Conventional Commits in
#      a throwaway repository, drops the commit that is not conventional, and
#      prints the next version. Then it reads the real history of this
#      repository to show what a history without the convention gives.
#   7. A version tag tied to the digests the release workflow pins: an
#      annotated tag that records them, a check that the tag and the pin file
#      agree, and (DELIBERATE) a hand-written tag that does not agree.
#   8. The footprint.
#
# What it creates: files in a temporary directory, which it removes at the end,
# and a throwaway git repository inside it. act runs in host mode, so a step
# runs on the machine that runs this script: the only steps are the ones in this
# file, the composite action's own steps (setup-go, then go mod download, go
# vet and go test on the catalog service) and a sleep. Nothing here touches a
# cluster, an account, a registry or this repository's refs: no tag, no
# release and no commit is made in the guide repository, and gh release is
# never run. The network is used to download the three tools from their GitHub
# releases, to let actions/setup-go fetch the Go toolchain and to let
# go mod download fetch the catalog module's dependencies.
#
# Run it from anywhere inside the guide repository; it finds the repository by
# its own path. Needs curl, git, tar, awk and bash; act in host mode also needs
# node, which the GitHub-hosted runners have.
set +e

# Read commands from stdin, one per line: print each exactly as it runs, then run it.
run() {
  local line
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    printf '$ %s\n' "$line"
    eval "$line" </dev/null 2>&1
  done
  echo
}
# Read one command (possibly several lines) from stdin, print it, run it.
runblock() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CI=$REPO/full-guide/examples/bookstore-platform/ci
APP=$REPO/full-guide/examples/bookstore-platform/app/catalog
PINS=$REPO/full-guide/examples/bookstore/kustomize/overlays/prod/images/kustomization.yaml
[ -f "$CI/actions/go-ci/action.yml" ] && [ -f "$CI/cliff.toml" ] && [ -f "$APP/go.mod" ] && [ -f "$PINS" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for tool in curl git tar awk node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "needs $tool on the PATH" >&2; exit 2; }
done

note() { [ -n "$LAB_SUMMARY" ] && echo "$*" >> "$LAB_SUMMARY"; return 0; }
fails=0
# expect WHAT COMMAND...: record whether the command succeeded.
expect() {
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then echo "CHECK ok: $what"; note "ok: $what"
  else echo "CHECK FAILED: $what"; note "FAILED: $what"; fails=$((fails + 1)); fi
}

ACT=v0.2.99
ZIZMOR=1.31.1
CLIFF=2.14.2
# act and zizmor: the SHA-256 of each asset, as the release publishes it
# (checksums.txt for act, the asset digest GitHub shows for zizmor). git-cliff
# publishes a SHA-512 file beside each archive, so its pin is a SHA-512: it is
# the checksum the release itself publishes (the release page also shows a
# SHA-256 asset digest, which this script does not use).
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    ACT_ASSET=act_Linux_x86_64.tar.gz; ACT_SHA=244abf6b011257ae959be907d618a8243863991020190c9107e151b545e32cdd
    ZZ_ASSET=zizmor-x86_64-unknown-linux-gnu.tar.gz; ZZ_SHA=d185f726bdaf92df78273217dfdd24ebcd6b0ef48cf3ce776ff5762b6e138c99
    GC_TARGET=x86_64-unknown-linux-gnu; GC_SHA=26d1f7c8ea2400f2ccb0b2e7f321635f600b583bf4cd1f7afaa5e8c24068ad1088a2504e0a4d9f4333d4bb20a80329327d9462634343ee3af91e1a7fbdc6f18a ;;
  Linux-aarch64)
    ACT_ASSET=act_Linux_arm64.tar.gz; ACT_SHA=e7544abd0d74a06fd63a158a45c0f935c54a3f8759bf4c615034b1eb66d3a950
    ZZ_ASSET=zizmor-aarch64-unknown-linux-gnu.tar.gz; ZZ_SHA=37eebbd5762a44f262d94875431b14a6d2402991e90a685113ea97b8b41be833
    GC_TARGET=aarch64-unknown-linux-gnu; GC_SHA=fd27768ea76fea8c3ba3f3247fef2f6604988b629f15e48bf40be5eaa08b8fef2e4087cc9c8af16bc522bc19cc369611fa7692101b513f63469ad58522708600 ;;
  Darwin-arm64)
    ACT_ASSET=act_Darwin_arm64.tar.gz; ACT_SHA=53e650238211e6af86458c252e896dac30497eb16fecf08dd7fef4d9ce6eec5b
    ZZ_ASSET=zizmor-aarch64-apple-darwin.tar.gz; ZZ_SHA=ad5aa633cd56215b11e6c51d51f90c7e6b22904a75047d1215abbd422f61d698
    GC_TARGET=aarch64-apple-darwin; GC_SHA=6ec30660233fcd73b92e9d888965945b6435d6fcd7120df8d7c0799faa46cf06d563d49de721ccf4387e6d61bdc5b37c8eb73273c7d9a0883b90cd9857c6ad9f ;;
  *) echo "no tool builds pinned for $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac
GC_ASSET=git-cliff-$CLIFF-$GC_TARGET.tar.gz

work=$(mktemp -d) && cd "$work" || exit 1
# Go makes its module cache read-only; GOFLAGS=-modcacherw below avoids that,
# and the chmod covers a cache that was written before the flag took effect.
cleanup() { cd /; chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"; }
trap cleanup EXIT
# fail MESSAGE: stop the lab; the trap removes everything, downloads included.
fail() { echo "STOP: $*" >&2; exit 2; }

# sum_of ALGO FILE: the digest of FILE, on Linux and on macOS.
sum_of() { case "$1" in 256) (sha256sum "$2" 2>/dev/null || shasum -a 256 "$2") | cut -d' ' -f1 ;; 512) (sha512sum "$2" 2>/dev/null || shasum -a 512 "$2") | cut -d' ' -f1 ;; esac; }
# verify ALGO FILE EXPECTED: show the result of the comparison. It stops
# nothing by itself; the silent guard after the download does.
verify() { if [ "$(sum_of "$1" "$2")" = "$3" ]; then echo "$2: SHA-$1 OK"; else echo "$2: SHA-$1 MISMATCH, expected $3"; fi; }

# Everything the lab writes lives under $work: act's cache, the Go toolchain
# it downloads, and Go's own caches. XDG_CACHE_HOME alone does not move Go's
# caches on macOS (GOCACHE is ~/Library/Caches/go-build there) and never moves
# the module cache (GOMODCACHE is ~/go/pkg/mod), so they are set by name.
export XDG_CACHE_HOME="$work/cache"
export GOPATH="$work/gopath" GOCACHE="$work/gocache" GOMODCACHE="$work/gopath/pkg/mod" GOFLAGS=-modcacherw
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@example.invalid
export GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p bin
export PATH="$work/bin:$PATH"

echo '## step 1: download act, zizmor and git-cliff, each checked against its published checksum'
run <<'CMD'
curl -fsSL -o "$ACT_ASSET" "https://github.com/nektos/act/releases/download/$ACT/$ACT_ASSET" && verify 256 "$ACT_ASSET" "$ACT_SHA"
curl -fsSL -o "$ZZ_ASSET" "https://github.com/zizmorcore/zizmor/releases/download/v$ZIZMOR/$ZZ_ASSET" && verify 256 "$ZZ_ASSET" "$ZZ_SHA"
curl -fsSL -o "$GC_ASSET" "https://github.com/orhun/git-cliff/releases/download/v$CLIFF/$GC_ASSET" && verify 512 "$GC_ASSET" "$GC_SHA"
CMD
# The guard that stops the lab: the displayed checks above stop nothing. A file
# that is missing or does not match is removed, and so is everything else.
[ "$(sum_of 256 "$ACT_ASSET")" = "$ACT_SHA" ] >/dev/null 2>&1 || { rm -f "$ACT_ASSET"; fail "act does not match its published SHA-256"; }
[ "$(sum_of 256 "$ZZ_ASSET")" = "$ZZ_SHA" ] >/dev/null 2>&1 || { rm -f "$ZZ_ASSET"; fail "zizmor does not match its published SHA-256"; }
[ "$(sum_of 512 "$GC_ASSET")" = "$GC_SHA" ] >/dev/null 2>&1 || { rm -f "$GC_ASSET"; fail "git-cliff does not match its published SHA-512"; }
tar -xzf "$ACT_ASSET" -C bin act && tar -xzf "$ZZ_ASSET" -C bin zizmor || fail "could not unpack act or zizmor"
tar -xzf "$GC_ASSET" -C bin --strip-components=1 "git-cliff-$CLIFF/git-cliff" || fail "could not unpack git-cliff"
run <<'CMD'
act --version
zizmor --version
git-cliff --version
CMD

# --------------------------------------------------------------------------
# A copy of a service repository: the composite action where GitHub looks for a
# local action, the catalog service, and the workflow that calls the action.
mkdir -p svc/.github/actions svc/.github/workflows svc/app
cp -R "$CI/actions/go-ci" svc/.github/actions/go-ci
cp -R "$APP" svc/app/catalog
cat > svc/.github/workflows/ci.yml <<'YAML'
name: ci
on:
  push:
permissions: {}
jobs:
  go:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - name: The steps every Go service shares, as one step
        uses: ./.github/actions/go-ci # zizmor: ignore[self-repository]
        with:
          working-directory: app/catalog
          cache: 'false' # act has no cache service here
YAML
(cd svc && git init -q -b main . && git add -A && git commit -qm "init" >/dev/null 2>&1)

echo '## step 2: the composite action, the workflow that calls it, and zizmor on both'
cd "$work/svc" || exit 1
run <<'CMD'
cat .github/workflows/ci.yml
CMD
runblock <<'CMD'
sed -n '/^inputs:/,$p' .github/actions/go-ci/action.yml
CMD
runblock <<'CMD'
zizmor --offline --no-progress --color never --format plain .github/workflows/ci.yml .github/actions/go-ci/action.yml 2>&1 | grep -v '^ INFO'
echo "zizmor exit code: ${PIPESTATUS[0]}"
CMD
zizmor --offline --no-progress --color never --format plain .github/workflows/ci.yml .github/actions/go-ci/action.yml >"$work/zz-good.txt" 2>&1
expect "zizmor reports nothing on the composite action and its caller" test $? -eq 0

# --------------------------------------------------------------------------
echo '## step 3: DELIBERATE, the same kind of action with an input written into run:'
mkdir -p "$work/bad/.github/actions/go-bad"
# INSECURE ON PURPOSE: ${{ inputs.test-flags }} is expanded into the script text
# before the shell runs, so whoever sets the input writes shell code.
cat > "$work/bad/.github/actions/go-bad/action.yml" <<'YAML'
name: go-bad
description: DELIBERATE, an input expanded into run:.
inputs:
  test-flags:
    description: Flags for go test.
    default: '-short'
runs:
  using: composite
  steps:
    - shell: bash
      run: go test ${{ inputs.test-flags }} ./...
YAML
cd "$work/bad" || exit 1
runblock <<'CMD'
zizmor --offline --no-progress --color never --format plain .github/actions/go-bad/action.yml 2>&1 | grep -v '^ INFO'
echo "zizmor exit code: ${PIPESTATUS[0]}"
CMD
zizmor --offline --no-progress --color never --format plain .github/actions/go-bad/action.yml 2>&1 | grep -q 'template-injection'
expect "zizmor flags the input written into run: as template-injection (deliberate)" test "${PIPESTATUS[1]}" -eq 0

# --------------------------------------------------------------------------
# act in host mode (-P ubuntu-latest=-self-hosted): the job's steps run on this
# machine, with no container. Its cache, and the Go toolchain setup-go fetches,
# go under $work/NAME.
cd "$work/svc" || exit 1
echo '## step 4: act runs the caller, so the composite action runs'
runblock <<'CMD'
XDG_CACHE_HOME="$work/act-go" act push -W .github/workflows/ci.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/act-go.log" 2>&1; echo "act exit code: $?"
grep -E '^\[ci/go\] +(⭐|✅|❌|🏁)|^\[ci/go\] +\| (ok|FAIL|--- FAIL)' "$work/act-go.log" | grep -v -E 'Post |Set up job|Complete job'
CMD
expect "act ran the composite action and the job succeeded" grep -q 'Job succeeded' "$work/act-go.log"
expect "go test ran on the catalog service inside the action" grep -q 'github.com/bookstore-platform/catalog' "$work/act-go.log"

# --------------------------------------------------------------------------
echo '## step 5: act ignores concurrency, so two runs of a cancelling group both finish'
cat > .github/workflows/hold.yml <<'YAML'
name: hold
on:
  push:
permissions: {}
# On GitHub, a run that starts while another run of this group is going cancels
# the older one.
concurrency:
  group: hold-${{ github.ref }}
  cancel-in-progress: true
jobs:
  hold:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - name: Wait 20 seconds, then say so
        run: sleep 20 && echo "finished, nothing cancelled this run"
YAML
git add -A >/dev/null 2>&1; git commit -qm "hold" >/dev/null 2>&1
run <<'CMD'
grep -A2 '^concurrency:' .github/workflows/hold.yml
CMD
runblock <<'CMD'
XDG_CACHE_HOME="$work/hold-a" act push -W .github/workflows/hold.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/hold-a.log" 2>&1 &
sleep 8
XDG_CACHE_HOME="$work/hold-b" act push -W .github/workflows/hold.yml -P ubuntu-latest=-self-hosted --no-cache-server >"$work/hold-b.log" 2>&1 &
wait
for r in a b; do echo "run $r:"; grep -E 'finished|Job (succeeded|failed)|cancel' "$work/hold-$r.log" | sed 's/^/  /'; done
CMD
expect "both runs finished, as act does not apply concurrency" test "$(grep -l 'Job succeeded' "$work/hold-a.log" "$work/hold-b.log" 2>/dev/null | wc -l)" -eq 2

# --------------------------------------------------------------------------
echo '## step 6: release notes with git-cliff, from Conventional Commits'
mkdir -p "$work/rel" && cd "$work/rel" || exit 1
git init -q -b main . >/dev/null 2>&1
# commit "SUBJECT" "DAY": a commit dated 2026-12-DAY. The commit dates are
# fixed, but the date in the notes heading is the day the lab runs: git-cliff
# stamps a --tag on unreleased commits with the current time.
commit() { echo "$1" >> history.txt; git add -A; GIT_AUTHOR_DATE="2026-12-$2T10:00:00Z" GIT_COMMITTER_DATE="2026-12-$2T10:00:00Z" git commit -qm "$1" >/dev/null 2>&1; }
commit "feat(catalog): add the books search endpoint" 01
GIT_COMMITTER_DATE="2026-12-01T11:00:00Z" git tag -a v0.1.0 -m "release v0.1.0"
commit "feat(catalog): add the author filter" 02
commit "fix(orders): reject a negative quantity" 02
commit "docs: explain the retry budget" 03
commit "chore: bump the linter" 04
commit "WIP stuff" 05
cp "$CI/cliff.toml" cliff.toml
runblock <<'CMD'
git log --format='%s' v0.1.0..HEAD
CMD
runblock <<'CMD'
git-cliff --config cliff.toml --unreleased --tag v0.2.0 2>&1 | grep -v -E '^$|INFO|WARN'
CMD
run <<'CMD'
git-cliff --config cliff.toml --bumped-version 2>/dev/null
CMD
expect "git-cliff proposes v0.2.0 for a feat since v0.1.0" test "$(git-cliff --config cliff.toml --bumped-version 2>/dev/null)" = v0.2.0

# What the same tool says about the guide repository's own history.
cd "$REPO" || exit 1
expect "the guide repository has the v1.0.0 tag the next block counts from" git rev-parse -q --verify refs/tags/v1.0.0
echo '# This repository, since its v1.0.0 tag: the subjects are chapter-prefixed, not conventional.'
runblock <<'CMD'
echo "commits since v1.0.0: $(git rev-list --count v1.0.0..HEAD)"
echo "lines in the notes it writes: $(git-cliff --config full-guide/examples/bookstore-platform/ci/cliff.toml --unreleased --tag v1.0.1 2>/dev/null | grep -c '^- ')"
echo "next version it proposes: $(git-cliff --config full-guide/examples/bookstore-platform/ci/cliff.toml --bumped-version 2>/dev/null)"
CMD
expect "git-cliff read the repository history without creating a tag" test -z "$(git tag --list 'v1.0.1')"

# --------------------------------------------------------------------------
echo '## step 7: a version tag tied to the digests the release workflow pins'
cd "$work/rel" || exit 1
mkdir -p images
cp "$PINS" images/kustomization.yaml
commit "chore(release): promote the catalog and orders digests" 06
# pins FILE: the digest-pinned images in a prod image-pins file, one "image: REF" line each.
pins() { awk '/^- digest:/ {d=$3} /^  newName:/ { if (d != "") print "image: " $2 "@" d; d = "" }' "${1:-/dev/stdin}"; }
# tag_matches TAG: the tag is annotated, and the image lines in its message are
# exactly the digest pins in the file at the tagged commit.
tag_matches() {
  local want got
  [ "$(git cat-file -t "refs/tags/$1" 2>/dev/null)" = tag ] || return 1
  want=$(git for-each-ref "refs/tags/$1" --format='%(contents)' | grep '^image: ' | sort)
  got=$(git show "$1^{commit}:images/kustomization.yaml" | pins | sort)
  [ -n "$want" ] && [ "$want" = "$got" ]
}
runblock <<'CMD'
declare -f pins tag_matches
CMD
run <<'CMD'
pins images/kustomization.yaml | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'
CMD
runblock <<'CMD'
{ echo "bookstore v0.2.0"; echo; pins images/kustomization.yaml; } > "$work/tag-message.txt"
git tag -a v0.2.0 -F "$work/tag-message.txt"
git cat-file -t v0.2.0
git for-each-ref refs/tags/v0.2.0 --format='%(contents)' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../'
CMD
runblock <<'CMD'
tag_matches v0.2.0 && echo "v0.2.0: the tag records exactly the digests the pin file holds" || echo "v0.2.0: MISMATCH"
CMD
expect "the tag v0.2.0 matches the pin file" tag_matches v0.2.0
echo '# DELIBERATE: a tag written by hand, with a digest that is not in the pin file.'
runblock <<'CMD'
{ echo "bookstore v0.2.1"; echo; echo "image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:0000000000000000000000000000000000000000000000000000000000000000"; } > "$work/tag-wrong.txt"
git tag -a v0.2.1 -F "$work/tag-wrong.txt"
tag_matches v0.2.1 && echo "v0.2.1: ok" || echo "v0.2.1: REFUSED, the tag names a digest the pin file does not hold"
CMD
expect "the hand-written tag v0.2.1 is refused (deliberate)" test "$(tag_matches v0.2.1 && echo ok || echo refused)" = refused
git tag -d v0.2.1 >/dev/null 2>&1
echo '# A breaking change after the tag moves the next version to a major one.'
commit "feat(payments)!: drop the v1 callback" 07
run <<'CMD'
git-cliff --config cliff.toml --bumped-version 2>/dev/null
CMD
expect "git-cliff proposes v1.0.0 after a breaking change" test "$(git-cliff --config cliff.toml --bumped-version 2>/dev/null)" = v1.0.0
cd "$REPO" || exit 1
expect "no tag was created in the guide repository (v0.2.0 is absent there)" test -z "$(git tag --list 'v0.2.0')"

# --------------------------------------------------------------------------
echo '## step 8: the footprint'
runblock <<'CMD'
du -sh "$work/bin" "$work/act-go" "$work/gopath" "$work/gocache" "$work" 2>/dev/null | sed "s#$work#WORK#"
command -v go >/dev/null 2>&1 && go env GOPATH GOCACHE GOMODCACHE | sed "s#$work#WORK#"
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory || echo "no /proc/pressure/memory on this machine"
free -m 2>/dev/null | sed -n 1,2p
CMD
echo "no cluster and no container were created, so there is no docker stats to take"
echo "## done: $fails check(s) failed"
note "checks failed: $fails"
[ "$fails" -eq 0 ]
exit $?
