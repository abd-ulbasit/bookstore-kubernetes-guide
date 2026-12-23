#!/usr/bin/env bash
# Chapter 18.04: vulnerability management at scale. Tier A (kind).
#
# Part A needs no cluster. It downloads Syft, Grype, Trivy, Node, Go and
# pip-audit at pinned releases, each checked against a SHA-256 written in this
# script, and then:
#   * scans the Bookstore's catalog module, its MLflow requirements and a small
#     npm fixture, fetches EPSS from the FIRST API and the CISA KEV catalog, and
#     ranks the findings by a written rule next to a CVSS-only order;
#   * checks each finding against a severity-by-exposure window and fails when
#     one is past it, then runs a "new findings only" gate;
#   * rescans a stored SBOM and the base-image digests the Bookstore pins, and
#     lists the findings published after the SBOM was stored;
#   * runs pip-audit on the three Bookstore ML requirement files, npm audit and
#     an npm override on the fixture, and a Go version bump and replace on a
#     copy of the catalog module.
# Part B runs only against a kind cluster you own: the kubectl context must
# start with kind-. It installs Dependency-Track 5 and PostgreSQL in the
# namespace p18-04-dt, uploads two SBOMs and reads the findings with EPSS and
# KEV, then removes them. It then installs DefectDojo 3, PostgreSQL and Valkey
# in p18-04-dd, imports a Grype and a Trivy report of the same fixture, shows
# what deduplication does, gives the asset an owner and an SLA, and reimports a
# fixed SBOM. Both namespaces are labelled restricted, hold only the baseline
# workloads, and are deleted at the end. Nothing here reaches a cloud: the only
# outbound traffic is to the public vulnerability feeds, the package registries
# and the image registries named below, plus one blobless git clone of this
# repository on GitHub, made only when the checkout is shallow or has no .git
# (see the setup section).
#
# The fixture's first-seen dates in Part A are written by this script, relative
# to today, so the window check has something to age. A real ledger is written
# by the pipeline the first time it sees a finding.
set +e

# Pinned releases. Each SHA-256 comes from the release's own checksum file or
# download page, see the chapter's tool table. Only linux/amd64 (the runner) and
# darwin/arm64 are listed.
SYFT_V=1.55.0
GRYPE_V=0.121.0
TRIVY_V=0.76.1
NODE_V=26.15.0
GO_V=1.26.10
PIPAUDIT_V=2.10.1

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
STEPNO=0
step() { STEPNO=$((STEPNO + 1)); [ "$STEPNO" -ge 25 ] && echo "# elapsed ${SECONDS}s"; echo "## step $STEPNO: $*"; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
BOOK="$REPO/full-guide/examples/bookstore"
[ -f "$BOOK/ci/scan.sh" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

# LAB_WORK, when set, is the directory to work in. The script never deletes a
# directory you supplied; only the mktemp directory it creates is removed, and
# LAB_KEEP=1 keeps that one too.
own=0; [ -z "${LAB_WORK:-}" ] && own=1
work=${LAB_WORK:-$(mktemp -d)}; mkdir -p "$work" && cd "$work" || exit 1
mkdir -p bin store out
have_cluster=0
PF_PIDS=""
cleanup() {
  for p in $PF_PIDS; do kill "$p" >/dev/null 2>&1; done
  if [ "$have_cluster" = 1 ]; then
    kubectl delete ns p18-04-dt p18-04-dd --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  if [ "$own" = 1 ] && [ "${LAB_KEEP:-0}" != 1 ]; then chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"; fi
}
trap cleanup EXIT

# The stored dates in part 6 are read from git history, so the history must be
# complete. A shallow checkout (actions/checkout fetches one commit by default)
# or a copy of the tree without .git gives every file the same date, and
# nothing would ever count as new. Without full history in REPO, read the
# history of the public repository instead: a blobless clone, which fetches
# commits and trees and no file contents. It is done here so that a failure
# stops the lab before the long parts, and the clone directory is removed
# first so that a rerun with the same LAB_WORK works. The dates of the two
# inputs are the same in either history unless a change edits them.
HIST=$REPO
if [ "$(git -C "$REPO" rev-parse --is-shallow-repository 2>/dev/null)" != false ]; then
  HIST=$work/history
  rm -rf "$HIST"
  git clone -q --filter=blob:none --no-checkout \
    https://github.com/abd-ulbasit/bookstore-kubernetes-guide.git "$HIST" >/dev/null 2>&1 \
    || { echo "no full git history here and the clone of the public repository failed" >&2; exit 2; }
fi
stored_date() { git -C "$HIST" log -1 --format=%cs -- "$1"; }
D_CATALOG=$(stored_date full-guide/examples/bookstore/app/catalog/go.mod)
# The ML tracking requirements are read from the commit the chapter's run was
# recorded on, not from the tree. The tree has since moved to an mlflow release
# that fixes CVE-2026-53995 (labs/18-04-mlflow-bump.sh records that change), and
# this lab needs the finding to work with. Everything else under $BOOK is a
# copy of the tree as it is.
TRACKING_REQ=full-guide/examples/bookstore/ml/tracking/requirements.txt
TRACKING_AT=f642abb0df348f62dfb4547432a9826c972d4c52
D_TRACKING=$(git -C "$HIST" log -1 --format=%cs "$TRACKING_AT" -- "$TRACKING_REQ")
[ -n "$D_CATALOG" ] && [ -n "$D_TRACKING" ] || { echo "no git date for the SBOM inputs" >&2; exit 2; }
rm -rf "$work/book" && cp -R "$BOOK" "$work/book" && BOOK="$work/book" || exit 1
git -C "$HIST" show "$TRACKING_AT:$TRACKING_REQ" >"$BOOK/ml/tracking/requirements.txt" &&
  grep -q '^mlflow==3\.17\.2$' "$BOOK/ml/tracking/requirements.txt" ||
  { echo "cannot read the recorded tracking requirements from commit $TRACKING_AT" >&2; exit 2; }

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) plat=linux_amd64 ;;
  Darwin-arm64) plat=darwin_arm64 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m): linux/amd64 and darwin/arm64 only" >&2; exit 2 ;;
esac
for t in curl jq tar python3 column; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on PATH" >&2; exit 2; }
done

sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# fetch URL SHA256 OUTFILE: download, then refuse the file unless the hash matches.
fetch() {
  if [ -f "$3" ] && [ "$(sha_of "$3")" = "$2" ]; then echo "verified $(basename "$3") $2"; return 0; fi
  curl -fsSL --retry 3 --connect-timeout 20 --max-time 600 -o "$3" "$1" || { echo "download failed: $1" >&2; return 1; }
  [ "$(sha_of "$3")" = "$2" ] || { echo "SHA-256 mismatch for $1" >&2; rm -f "$3"; return 1; }
  echo "verified $(basename "$3") $2"
}
curlj() { curl -fsS --retry 3 --connect-timeout 20 -m 90 -A "p18-04-lab" "$@"; }
daysago() { date -u -d "-$1 days" +%F 2>/dev/null || date -u -v-"$1"d +%F; }
today=$(date -u +%F)

install_tools() {
  local s_sha g_sha t_sha t_name nd_sha nd_name go_sha go_name
  case "$plat" in
    linux_amd64)
      s_sha=bb65249542db5fedeeb4d3f9b018b75e7264dbfbbb10486f044581a92f90490d
      g_sha=64e07133d3486115de647a66581461dccf5c732748a0a3119077395565f15519
      t_sha=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0; t_name=Linux-64bit
      nd_sha=a531f5c08156828506cb0db029ef0ed4c4411482a2961763bcb1408ff2dbc0c0; nd_name=linux-x64
      go_sha=ccfe7ae822d2c2f41f4fe7c956199967a4dac22d0ee0d2b2bfdb440aab3b20c5; go_name=linux-amd64 ;;
    darwin_arm64)
      s_sha=1217c258bd5eb91ef3189cf22a82e02f9cac07e4ce934350f428e93aff674625
      g_sha=7be39d3a0428c664ce0183e4aba31ed9accffce9eda7e7f6fa84e9c512285f27
      t_sha=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5; t_name=macOS-ARM64
      nd_sha=6de622de10ad1bd66a25d6d5d9cef09aafc9b9985a79e83dfa0d52f0c93be406; nd_name=darwin-arm64
      go_sha=0b5183492292ada170f9b561a834863808dd02edba599e4ad0e89899330020b3; go_name=darwin-arm64 ;;
  esac
  # A download that fails its check stops the lab; the run block that calls this
  # function is evaluated in this shell, so exit ends the script.
  fetch "https://github.com/anchore/syft/releases/download/v$SYFT_V/syft_${SYFT_V}_${plat}.tar.gz" "$s_sha" syft.tgz && tar -xzf syft.tgz -C bin syft || exit 2
  fetch "https://github.com/anchore/grype/releases/download/v$GRYPE_V/grype_${GRYPE_V}_${plat}.tar.gz" "$g_sha" grype.tgz && tar -xzf grype.tgz -C bin grype || exit 2
  fetch "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_${t_name}.tar.gz" "$t_sha" trivy.tgz && tar -xzf trivy.tgz -C bin trivy || exit 2
  fetch "https://nodejs.org/dist/v$NODE_V/node-v$NODE_V-$nd_name.tar.gz" "$nd_sha" node.tgz && { [ -x node/bin/node ] || { mkdir -p node && tar -xzf node.tgz -C node --strip-components=1; }; } || exit 2
  fetch "https://go.dev/dl/go$GO_V.$go_name.tar.gz" "$go_sha" go.tgz && { [ -x go/bin/go ] || tar -xzf go.tgz; } || exit 2
}

# pip-audit and every package it needs, pinned with hashes. pip refuses any
# file whose hash is not listed. Wheels for Python 3.12 to 3.14 on linux/amd64
# and macOS/arm64 are listed, so the file works on the runner and on a Mac.
cat >pip-audit-requirements.txt <<'REQ'
boolean.py==5.0 \
    --hash=sha256:ef28a70bd43115208441b53a045d1549e2f0ec6e3d08a9d142cbc41c1938e8d9
cachecontrol==0.15.0 \
    --hash=sha256:10b7ab4387355ad9361d5b89bc0f6758e48099017be173241c4e0f20d9e1dad2
certifi==2026.11.20 \
    --hash=sha256:7422df25243767b9877031a2248cb14d09ddac9beee846f4cef3d5c9191d488f
charset-normalizer==3.5.3 \
    --hash=sha256:26c6ad87bb79628954b52f8f7b9e18ab5cd9667546712ded9689fb7677e630d6 \
    --hash=sha256:499e4bbeb1e79b14756311a1d12cb88112f244423e152d80981d9bcaff3279fa \
    --hash=sha256:656b9744bac4493561d28b56d7d646afd7a8471254ef7004d849aa8368020037 \
    --hash=sha256:6c80b4e83e2fbddd25fe27804cdfc45ef71bb387522caa575af42118d72dc970 \
    --hash=sha256:7a7e5bb8974842ad747d4a2b9fb928f84c3cdbe2c2fd7e405197fc1a1badaeaa \
    --hash=sha256:8231365b03b702b516aad35c9515694177ac31c9dc6240326f07308a4c45c708 \
    --hash=sha256:84356c7b7ddf090e3e4692cb99fc820e6189b5f6662ca7e8589f41095cc8efca \
    --hash=sha256:92bf85ecec3ad6374ae50d870bd1deb34de12bc1158b5fd09036d4c435c6f58c \
    --hash=sha256:96e268b0cbda016ac519513294fcd17032264085b600abaac58b93049477e132 \
    --hash=sha256:e5e4785d8a0adeadfbdf75f4efc357911842674651cbafd7e97f69b11ec3cbc6 \
    --hash=sha256:ee9de080e8d6221bbe4ba2667367b1cee0f47a53f60ffc5e431b698cd2f2b214
cyclonedx-python-lib==11.14.0 \
    --hash=sha256:c0ead422aba6888b749fa167e05fb08914d08eca54e68790099efd68637263f6
defusedxml==0.7.1 \
    --hash=sha256:a352e7e428770286cc899e2542b6cdaedb2b4953ff269a210103ec58f6198a61
filelock==4.4.2 \
    --hash=sha256:6387bd4d45630542a034e393a66e014c9b65a31c5f384b8bdbe383084d9ff55d
idna==3.21 \
    --hash=sha256:387ab0bbea1ee7a196ea5b24eb007bad0242cc3127fe96713939942bc9e720d7
license-expression==30.4.4 \
    --hash=sha256:421788fdcadb41f049d2dc934ce666626265aeccefddd25e162a26f23bcbf8a4
markdown-it-py==4.3.0 \
    --hash=sha256:7aa1511a46c39138de78d9eba92ce47e63124d8003fc98b3a351909e04239efa
mdurl==0.1.2 \
    --hash=sha256:84008a41e51615a49fc9966191ff91509e3c40b939176e643fd50a5c2196b8f8
msgpack==1.2.4 \
    --hash=sha256:112933726919f4239646cca9572e2c2fa5626358c670da8440aac09403100a48 \
    --hash=sha256:36258fd0909e1bf26e94604439108846432abe4ffa9a23c9dc2f6f1c60f94b60 \
    --hash=sha256:55e6106d2d085af42b2de72efeb38ed255241a24b32295ca889707c1d679c442 \
    --hash=sha256:5d65b791ce4283e02b6267742ad540899155e1b32887b9cbdda47f38f5a076b5 \
    --hash=sha256:7fabd415c41e62006c6641fcdf5b3e866f581c4e11c58328c0d0f69584b9577d \
    --hash=sha256:c4d5bbdbea8f5669b3a734d6c226772804fb120848f99cbe63a0ddee63b049c9 \
    --hash=sha256:c97f5f17407e1761f23f1944be33cbf1d5ce67017db32544dcd5e16e0b1b4a3b \
    --hash=sha256:dc9dc681958e69f46b9f37def3e7fd6cc5dcfaa5943fb00bfe9c223a1a1052f6
packageurl-python==0.17.6 \
    --hash=sha256:31a85c2717bc41dd818f3c62908685ff9eebcb68588213745b14a6ee9e7df7c9
packaging==26.4 \
    --hash=sha256:81383611a09c1bc0b08b76e0fd5829d7c6824c65b27a6aee339da133f4233ea2
pip-requirements-parser==32.0.1 \
    --hash=sha256:4659bc2a667783e7a15d190f6fccf8b2486685b6dba4c19c3876314769c57526
pip-api==0.0.35 \
    --hash=sha256:66990d0da25378555cbb538db79384bab92d4617c6350dfd7a2126ba2a3a9894
pip-audit==2.10.1 \
    --hash=sha256:99ef3f600a317c1945f1e89e227ef26e1c2d618429b8bd3fa6f4f7c440c4611a
platformdirs==4.14.10 \
    --hash=sha256:07e98f10d92bf06a67da3ed7c0ddaf972b44d2325294e42e63bf7ac56eb98207
py-serializable==2.2.0 \
    --hash=sha256:2cce775abc5aac12115f9ff572a145c7276d04a770090334bd4e51ed9c782415
pygments==2.21.0 \
    --hash=sha256:2363c69b61c4a97c838da3b130dcd6468f4848992b21a82f2a63ec34377137d9
pyparsing==3.3.3 \
    --hash=sha256:ece8c00a69cf01b45d0b1dedabb469c90d8caf996d4fda40f147627a122849a4
requests==2.34.2 \
    --hash=sha256:2a0d60c172f83ac6ab31e4554906c0f3b3588d37b5cb939b1c061f4907e278e0
rich==15.0.0 \
    --hash=sha256:33bd4ef74232fb73fe9279a257718407f169c09b78a87ad3d296f548e27de0bb
sortedcontainers==2.4.0 \
    --hash=sha256:a163dcaede0f1c021485e957a39245190e74249897e2ae4b2aa38595db237ee0
tomli==2.5.0 \
    --hash=sha256:22185fad8a1e622f064e78008018a0dd3323550dcb479cb7a1d296888d74024f \
    --hash=sha256:32a7b79ac57a2e83670ce329ccf675798bc5a2094783a63676866b70503f2e2b \
    --hash=sha256:463b16086865b97facd8d0b3fb4cb7c544e3f58d2a69dc3113d6db9653fdb043 \
    --hash=sha256:521345fd1f19d45b8df87657aaa38b6f2ca3800059fadf428e7ebf479a383646 \
    --hash=sha256:5d8bac3d603c97e6854424e5b2b5b741bdbde387e09f162fb0446812b4a8362b \
    --hash=sha256:6cf74416bdc94ae458b14e37286c1073081850ac8459a00d0c5efef5d44294c6 \
    --hash=sha256:7ac2027d37c3afbdf4bdd377f2676f6f1d2122a5be1f1137b49dced590b37e75 \
    --hash=sha256:9ebf8d19b17bd0daeb7b7dec81a946a439b753942fd0210d6e96c532249eea6b \
    --hash=sha256:e12bbcd32897272fb05929110362ae9ff4c1b9bb26bd9e971e71dcd3275b4c3d
tomli-w==1.2.0 \
    --hash=sha256:188306098d013b691fcadc011abd66727d3c414c571bb01b1a174ba8c983cf90
urllib3==2.8.0 \
    --hash=sha256:0cf3cae568d36aa9576b28dfb35f11328f1cb974ca7647d9475ebb86c75ac6e3
REQ

export PATH="$work/bin:$work/node/bin:$work/go/bin:$PATH"
export GRYPE_DB_CACHE_DIR="$work/grype-db" GRYPE_CHECK_FOR_APP_UPDATE=false SYFT_CHECK_FOR_APP_UPDATE=false
export TRIVY_CACHE_DIR="$work/trivy-cache" TRIVY_DISABLE_TELEMETRY=true
export npm_config_cache="$work/npm-cache" npm_config_update_notifier=false npm_config_fund=false
export GOPATH="$work/gopath" GOCACHE="$work/gocache" GOFLAGS=-modcacherw GOTOOLCHAIN=local GOTELEMETRY=off

echo "# elapsed ${SECONDS}s"
echo '## part 1: tools, pinned and checked'

step 'download each tool at a pinned release and check its SHA-256'
run <<'CMD'
install_tools
CMD
run <<'CMD'
python3 -m venv pip-audit-venv && pip-audit-venv/bin/pip install -q --require-hashes --no-deps -r pip-audit-requirements.txt
ln -s "$work/pip-audit-venv/bin/pip-audit" bin/pip-audit
CMD
run <<'CMD'
echo "syft $(syft version | awk '/^Version/ {print $2}')"; echo "grype $(grype version | awk '/^Version/ {print $2}')"; echo "trivy $(trivy --version | head -1 | awk '{print $2}')"
echo "node $(node --version)  npm $(npm --version)"; go version | awk '{print $1, $3}'; pip-audit --version
CMD

step 'update the Grype database and say how old it is'
run <<'CMD'
grype db update -q; grype db status | grep -E '^(Schema|Built|Status)'
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 2: findings to rank'

step 'three SBOMs: the catalog module, the MLflow requirements, and an npm fixture with two known dependencies'
mkdir -p fix
cat >fix/package.json <<'JSON'
{
  "name": "p18-04-fixture",
  "version": "1.0.0",
  "private": true,
  "dependencies": {
    "jquery": "3.4.1",
    "mkdirp": "0.5.1"
  }
}
JSON
mkdir -p src-tracking && cp "$BOOK/ml/tracking/requirements.txt" src-tracking/requirements.txt
run <<'CMD'
(cd fix && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null && npm ls --package-lock-only --all | sed 's/@/ /')
CMD
run <<'CMD'
syft dir:"$BOOK/app/catalog" -q -o cyclonedx-json=store/catalog.cdx.json
syft dir:src-tracking -q -o cyclonedx-json=store/ml-tracking.cdx.json
syft dir:fix -q -o cyclonedx-json=store/node-fixture.cdx.json
for f in store/*.cdx.json; do echo "$f: $(jq '.components | length' "$f") components"; done
CMD

cat >norm.jq <<'JQ'
# One row per Grype match. --by-cve makes the id a CVE, so EPSS and KEV (both
# keyed by CVE) can be joined on it.
[.matches[] | {
  app: $app,
  pkg: .artifact.name,
  version: .artifact.version,
  cve: .vulnerability.id,
  advisory: (.relatedVulnerabilities[0].id // .vulnerability.id),
  severity: .vulnerability.severity,
  cvss: ([.vulnerability.cvss[]?.metrics.baseScore] | max),
  fixed: (.vulnerability.fix.versions[0] // null)
}]
JQ

step 'scan the stored SBOMs with Grype, one row per CVE'
run <<'CMD'
for a in catalog ml-tracking node-fixture; do
  grype sbom:store/$a.cdx.json --by-cve -q -o json | jq --arg app "$a" -f norm.jq > out/$a.json
  echo "$a: $(jq length out/$a.json) findings"
done
jq -s 'add' out/catalog.json out/ml-tracking.json out/node-fixture.json > findings.json
jq -r '.[] | [.app, .cve, .pkg + " " + .version, .severity, (.cvss // "n/a")] | @tsv' findings.json | column -t -s "$(printf '\t')"
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 3: ranking'

step 'fetch EPSS from the FIRST API for these CVEs, and the CISA KEV catalog'
run <<'CMD'
cves=$(jq -r '[.[].cve] | unique | join(",")' findings.json); echo "${#cves} characters in the cve parameter (limit 2000)"
curlj "https://api.first.org/data/v1/epss?cve=$cves" -o epss.json && jq -r '"EPSS scores: \(.data | length), score date \(.data[0].date)"' epss.json
CMD
run <<'CMD'
KEV_URL=https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json
curlj -m 120 "$KEV_URL" -o kev.json || curlj -m 120 https://raw.githubusercontent.com/cisagov/kev-data/main/known_exploited_vulnerabilities.json -o kev.json
jq -r '"KEV catalog \(.catalogVersion): \(.count) entries, released \(.dateReleased)"' kev.json
jq -r '.vulnerabilities[0] | keys | join(" ")' kev.json
CMD

cat >rank.jq <<'JQ'
# The ordering rule, as code.
#   tier 1: the CVE is in the CISA KEV catalog        (exploited now)
#   tier 2: EPSS is 0.10 or more                      (likely to be exploited)
#   tier 3: everything else
# Inside tier 1 and tier 2 the higher EPSS goes first. Inside tier 3 the
# higher CVSS goes first, then the higher EPSS.
($epss[0].data | map({key: .cve, value: {epss: (.epss | tonumber), pct: (.percentile | tonumber)}}) | from_entries) as $e
| ($kev[0].vulnerabilities | map({key: .cveID, value: {due: .dueDate, added: .dateAdded}}) | from_entries) as $k
| map(. + {epss: ($e[.cve].epss // 0), pct: ($e[.cve].pct // 0), kev: ($k[.cve] != null), kev_added: ($k[.cve].added // null)})
| map(. + {tier: (if .kev then 1 elif .epss >= 0.10 then 2 else 3 end)})
| sort_by([.tier, (if .tier < 3 then -.epss else -(.cvss // 0) end), -.epss])
JQ

step 'rank by the rule, and by CVSS alone'
run <<'CMD'
jq --slurpfile epss epss.json --slurpfile kev kev.json -f rank.jq findings.json > ranked.json
jq -r '["rank","tier","cve","package","cvss","epss","kev"], (to_entries[] | [(.key + 1), .value.tier, .value.cve, (.value.pkg + " " + .value.version), (.value.cvss // "n/a"), (((.value.epss * 1000 | round) / 10 | tostring) + "%"), .value.kev]) | @tsv' ranked.json | column -t -s "$(printf '\t')"
CMD
run <<'CMD'
jq -r 'sort_by(-(.cvss // 0)) | ["rank","cve","package","cvss"], (to_entries[] | [(.key + 1), .value.cve, (.value.pkg + " " + .value.version), (.value.cvss // "n/a")]) | @tsv' ranked.json | column -t -s "$(printf '\t')"
CMD

step 'the worked example: a lower CVSS outranks a higher one'
run <<'CMD'
for id in CVE-2021-44906 CVE-2020-11023; do
  jq -r --arg id "$id" 'sort_by(-(.cvss // 0)) as $c | . as $r | .[] | select(.cve == $id) | . as $f |
    "\($f.cve) \($f.pkg) \($f.version): CVSS \($f.cvss) (\($f.severity)), EPSS \(($f.epss * 1000 | round) / 10)%, KEV \($f.kev), rule rank \(($r | map(.cve) | index($id)) + 1), CVSS-only rank \(($c | map(.cve) | index($id)) + 1)"' ranked.json
done
CMD

step "Grype's own risk column, which reads the same two feeds, for the fixture"
run <<'CMD'
grype sbom:store/node-fixture.cdx.json --by-cve --sort-by risk -q
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 4: windows'

cat >sla.json <<'JSON'
{
  "epss_bump_at": 0.10,
  "windows_days": {
    "kev":      {"internet": 3,  "internal": 14},
    "critical": {"internet": 7,  "internal": 14},
    "high":     {"internet": 14, "internal": 30},
    "medium":   {"internet": 30, "internal": 90},
    "low":      {"internet": 90, "internal": 180}
  }
}
JSON
cat >apps.json <<'JSON'
{"node-fixture": "internet", "catalog": "internal", "ml-tracking": "internal"}
JSON
cat >sla-check.sh <<'SH'
#!/usr/bin/env bash
# usage: sla-check.sh RANKED LEDGER SLA APPS TODAY
# Prints one row per finding with its window, and exits 1 if any finding is
# past its window. A finding in KEV takes the "kev" row. Otherwise its severity
# row applies, moved up one row when EPSS is at or above the bump threshold.
# A finding with no ledger entry was first seen today.
set -u
rows=$(jq --slurpfile ledger "$2" --slurpfile sla "$3" --slurpfile apps "$4" --arg today "$5" '
  def up: {"low":"medium","medium":"high","high":"critical","critical":"critical"}[.];
  def days($d): ($d | strptime("%Y-%m-%d") | mktime) / 86400 | floor;
  map(. as $f
    | ($apps[0][$f.app]) as $exp
    | (($f.severity | ascii_downcase) as $s | if $s == "negligible" or $s == "unknown" then "low" else $s end) as $sev
    | (if $f.kev then "kev" elif $f.epss >= $sla[0].epss_bump_at then ($sev | up) else $sev end) as $band
    | ($sla[0].windows_days[$band][$exp]) as $win
    | ($ledger[0][$f.app + "|" + $f.cve] // $today) as $first
    | (days($today) - days($first)) as $age
    | {app: $f.app, cve: $f.cve, exposure: $exp, band: $band, window: $win, age: $age, left: ($win - $age), overdue: ($age > $win)})' "$1")
jq -r '(["cve","app","exposure","band","window","age","left","status"],
        (.[] | [.cve, .app, .exposure, .band, .window, .age, .left, (if .overdue then "OVERDUE" else "ok" end)])) | @tsv' <<<"$rows" | column -t -s "$(printf '\t')"
overdue=$(jq '[.[] | select(.overdue)] | length' <<<"$rows")
echo "$overdue finding(s) past their window"
[ "$overdue" = 0 ]
SH
chmod +x sla-check.sh

# First-seen dates: written here, relative to today, standing in for a ledger.
jq -n --arg a "$(daysago 6)" --arg b "$(daysago 40)" --arg c "$(daysago 20)" --arg d "$(daysago 10)" --arg e "$(daysago 100)" --arg f "$(daysago 33)" '{
  "node-fixture|CVE-2020-11023": $a, "node-fixture|CVE-2020-11022": $a,
  "node-fixture|CVE-2021-44906": $a, "node-fixture|CVE-2020-7598": $b,
  "catalog|CVE-2026-63209": $c, "catalog|CVE-2026-116591": $d, "catalog|CVE-2026-39824": $e,
  "ml-tracking|CVE-2026-53995": $f}' > ledger.json

step 'the window table, the exposure of each service, and the first-seen ledger'
run <<'CMD'
jq -c '.windows_days | to_entries[] | {band: .key, internet: .value.internet, internal: .value.internal}' sla.json; cat apps.json; jq -c 'to_entries[]' ledger.json | head -3
CMD

step 'deliberate: the window check, as a pipeline stage runs it, exits 1 while findings are overdue'
run <<'CMD'
./sla-check.sh ranked.json ledger.json sla.json apps.json "$today"; echo "exit=$?"
CMD

step 'a control: the same check on a ledger where every finding was first seen yesterday must pass'
run <<'CMD'
jq 'map_values("'"$(daysago 1)"'")' ledger.json > ledger-fresh.json
./sla-check.sh ranked.json ledger-fresh.json sla.json apps.json "$today"; echo "exit=$?"
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 5: the new-findings-only gate'

cat >gate.sh <<'SH'
#!/usr/bin/env bash
# usage: gate.sh all|new CURRENT BASELINE
# Fails on a High or Critical finding. "all" counts every finding. "new" counts
# only those whose key (cve|package|version) is not in the baseline.
set -u
jq -r --arg mode "$1" --slurpfile base "$3" '
  ($base[0] | map(.cve + "|" + .pkg + "|" + .version)) as $known
  | map(select((.severity == "High" or .severity == "Critical")
      and ($mode == "all" or ((.cve + "|" + .pkg + "|" + .version) as $k | $known | index($k) | not))))
  | (.[] | "\(.severity) \(.cve) \(.pkg) \(.version)"), "gate \($mode): \(length) blocking finding(s)"' "$2" | tee gate.out
grep -q '^gate .*: 0 blocking' gate.out
SH
chmod +x gate.sh

step 'the baseline is the accepted findings of the fixture; then a change adds lodash 4.17.15'
run <<'CMD'
cp out/node-fixture.json baseline.json
cp -R fix fix-new && (cd fix-new && npm pkg set dependencies.lodash=4.17.15 >/dev/null && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null && npm ls --package-lock-only --all | sed 's/@/ /')
syft dir:fix-new -q -o cyclonedx-json=out/node-new.cdx.json
grype sbom:out/node-new.cdx.json --by-cve -q -o json | jq --arg app node-fixture -f norm.jq > current.json
echo "baseline $(jq length baseline.json) findings, current $(jq length current.json)"
CMD

step 'deliberate: a gate that counts every High or Critical finding blocks this change, and every later one'
run <<'CMD'
./gate.sh all current.json baseline.json; echo "exit=$?"
CMD

step 'deliberate: the new-findings-only gate blocks the change, for lodash only'
run <<'CMD'
./gate.sh new current.json baseline.json; echo "exit=$?"
CMD

step 'a change that adds nothing passes the new-findings-only gate, although the old criticals remain'
run <<'CMD'
./gate.sh new baseline.json baseline.json; echo "exit=$?"
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 6: rescan'

step 'the store: each SBOM with the date it was stored, which is when its input last changed in git'
cat >store/index.json <<JSON
[
  {"name": "catalog",     "sbom": "store/catalog.cdx.json",     "stored": "$D_CATALOG"},
  {"name": "ml-tracking", "sbom": "store/ml-tracking.cdx.json", "stored": "$D_TRACKING"}
]
JSON
run <<'CMD'
jq -c '.[]' store/index.json
CMD

cat >rescan.sh <<'SH'
#!/usr/bin/env bash
# usage: rescan.sh INDEX
# Rescans every stored SBOM with today's Grype database. For each finding it
# asks OSV when the advisory was published, and marks the finding NEW when that
# is after the day the SBOM was stored: a vulnerability disclosed after the
# build, which a build-time scan could not have seen.
set -u
grype db update -q
jq -c '.[]' "$1" | while read -r e; do
  name=$(jq -r .name <<<"$e"); sbom=$(jq -r .sbom <<<"$e"); stored=$(jq -r .stored <<<"$e")
  grype "sbom:$sbom" --by-cve -q -o json </dev/null | jq --arg app "$name" -f norm.jq > "out/rescan-$name.json"
  for adv in $(jq -r '.[].advisory' "out/rescan-$name.json" | sort -u); do
    echo "$adv $(curl -fsS -m 30 "https://api.osv.dev/v1/vulns/$adv" </dev/null | jq -r '.published // empty')"
  done > "out/rescan-$name.published"
  echo "$name stored $stored: $(jq length "out/rescan-$name.json") findings now"
  jq -r --arg stored "$stored" --rawfile pub "out/rescan-$name.published" '
    ($pub | split("\n") | map(select(length > 0) | split(" ")) | map({(.[0]): .[1]}) | add) as $p
    | .[] | ($p[.advisory] // "unknown") as $d
    | "  " + (if $d != "unknown" and ($d[0:10] > $stored) then "NEW " else "old " end) + .cve + " " + .advisory + " published " + $d[0:10] + " " + .pkg + " " + .version' "out/rescan-$name.json"
done
SH
chmod +x rescan.sh

step 'rescan the stored SBOMs'
run <<'CMD'
./rescan.sh store/index.json
CMD

step 'rescan the base images the Bookstore pins by digest, as a scheduled job would'
run <<'CMD'
grep -h '^FROM .*@sha256' "$BOOK"/app/*/Dockerfile | grep -v ' AS ' | awk '{print $2}' | sed 's/:[^@/]*@/@/' | sort -u > digests.txt; cat digests.txt
CMD
run <<'CMD'
for ref in $(cat digests.txt); do
  grype "registry:$ref" --by-cve -q -o json > out/digest.json
  echo "$ref: $(jq '.matches | length' out/digest.json) findings: $(jq -r '[.matches[].vulnerability.severity] | group_by(.) | map("\(length) \(.[0])") | join(", ")' out/digest.json)"
done
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 7: Python, Node and Go: what to do when the fix is not a bump'

step 'pip-audit on the three Bookstore ML requirement files'
run <<'CMD'
for s in serve train tracking; do
  echo "== $s"; pip-audit -r "$BOOK/ml/$s/requirements.txt" --no-deps --disable-pip --progress-spinner off 2>&1 | grep -v '^WARNING'; echo "exit=${PIPESTATUS[0]}"
done
CMD

step 'the same requirements against a second source, OSV'
run <<'CMD'
pip-audit -r "$BOOK/ml/tracking/requirements.txt" --no-deps --disable-pip --progress-spinner off -s osv 2>&1 | grep -v '^WARNING'; echo "exit=${PIPESTATUS[0]}"
CMD

step 'npm audit on the fixture, and the path that brings the critical package in'
run <<'CMD'
(cd fix && npm audit 2>&1 | sed 's/@/ /g'; echo "exit=${PIPESTATUS[0]}")
CMD
run <<'CMD'
(cd fix && npm ls --package-lock-only --all minimist 2>&1 | sed 's/@/ /g')
CMD

step 'an override: force the transitive package to a fixed version, and prove it took'
run <<'CMD'
cp -R fix fix-override
(cd fix-override && npm pkg set overrides.minimist=1.2.8 >/dev/null && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null
 grep -A2 '"overrides"' package.json; npm ls --package-lock-only minimist 2>&1 | sed 's/@/ /g'; npm audit 2>&1 | sed 's/@/ /g'; echo "exit=${PIPESTATUS[0]}")
CMD

step 'Go: who pulls in the vulnerable module, then raise it in your own go.mod'
run <<'CMD'
cp -R "$BOOK/app/catalog" gocat
(cd gocat && go mod why -m github.com/klauspost/compress 2>&1 | grep -v downloading)
(cd gocat && go mod graph 2>&1 | grep ' github.com/klauspost/compress@' | sed 's/@/ /g')
CMD
run <<'CMD'
FIXED=v1.20.2
(cd gocat && go get github.com/klauspost/compress@"$FIXED" 2>&1 | grep -v downloading; grep klauspost go.mod
 syft dir:. -q -o cyclonedx-json=../out/gocat.cdx.json && grype sbom:../out/gocat.cdx.json -q)
CMD

step 'Go: a replace directive pins a module for this build only, whatever the graph asks for'
run <<'CMD'
NEW=v0.44.0
(cd gocat && go mod edit -replace golang.org/x/sys=golang.org/x/sys@"$NEW" && tail -1 go.mod && go list -m golang.org/x/sys 2>&1 | grep -v downloading)
CMD

echo "# elapsed ${SECONDS}s"
echo '## part 8: Dependency-Track, on a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "part 8 refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
have_cluster=1

# Pod Security labels at restricted, as 05.09 writes them.
psa() {
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
}
rand() { openssl rand -hex "$1"; }

# Wait up to 300 seconds for p18-04 namespaces from an earlier run to go.
for i in $(seq 1 60); do
  [ "$(kubectl get ns p18-04-dt p18-04-dd --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && break
  kubectl delete ns p18-04-dt p18-04-dd --ignore-not-found --wait=false >/dev/null 2>&1; sleep 5
done

# Shared pieces of the two installs: PostgreSQL, a default-deny policy and the
# DNS allow. Pinned by digest, tag in the comment.
POSTGRES='postgres:18.6-alpine@sha256:9ba53c7d41ea093baf5c1ba635ba5434c4f979880527d49bb7d9237d3193085b' # 18.6-alpine
postgres_yaml() { # NAMESPACE SECRET
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: postgres
  namespace: $1
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: postgres
  namespace: $1
  labels:
    app.kubernetes.io/name: postgres
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: postgres
  template:
    metadata:
      labels:
        app.kubernetes.io/name: postgres
    spec:
      serviceAccountName: postgres
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        fsGroup: 70
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $POSTGRES
          env:
            - name: PGDATA
              value: /var/lib/postgresql/data
          envFrom:
            - secretRef:
                name: $2
          ports:
            - containerPort: 5432
              name: pg
          readinessProbe:
            exec:
              command: ["sh", "-c", "pg_isready -U \$POSTGRES_USER -d \$POSTGRES_DB"]
            periodSeconds: 3
            failureThreshold: 40
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              memory: 512Mi
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql
            - name: run
              mountPath: /var/run/postgresql
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          emptyDir: {}
        - name: run
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: postgres
  namespace: $1
spec:
  selector:
    app.kubernetes.io/name: postgres
  ports:
    - port: 5432
      targetPort: pg
YAML
}
netpol_yaml() { # NAMESPACE
  cat <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $1
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: $1
spec:
  podSelector: {}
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
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-postgres
  namespace: $1
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: postgres
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {}
      ports:
        - port: 5432
YAML
}
waitfor() { # NAMESPACE KIND/NAME SECONDS
  kubectl -n "$1" rollout status "$2" --timeout="${3}s"
}
pf() { # NAMESPACE SVC LOCALPORT REMOTEPORT
  kubectl -n "$1" port-forward "svc/$2" "$3:$4" >/dev/null 2>&1 &
  PF_PIDS="$PF_PIDS $!"
  for i in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$3/" && return 0; sleep 1; done
  return 1
}

step 'the namespace at restricted, the secrets, a default-deny policy, and PostgreSQL'
DT_IMG='ghcr.io/dependencytrack/apiserver:5.2.3@sha256:d676e488cd25b4d4fc20c0354521ae0a647778da2c8bb81482b8959c32474535' # 5.2.3
run <<'CMD'
psa p18-04-dt | kubectl apply -f -
CMD
kubectl -n p18-04-dt create secret generic dt-db --from-literal=POSTGRES_DB=dtrack --from-literal=POSTGRES_USER=dtrack --from-literal=POSTGRES_PASSWORD="$(rand 16)" >/dev/null
DTDB_PW=$(kubectl -n p18-04-dt get secret dt-db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)
kubectl -n p18-04-dt create secret generic dt-app --from-literal=DT_DATASOURCE_USERNAME=dtrack --from-literal=DT_DATASOURCE_PASSWORD="$DTDB_PW" --from-literal=DT_SECRET_MANAGEMENT_DATABASE_KEK="$(openssl rand -base64 32)" >/dev/null
netpol_yaml p18-04-dt > dt-netpol.yaml
cat >>dt-netpol.yaml <<'YAML'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-apiserver-egress
  namespace: p18-04-dt
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: apiserver
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: postgres
      ports:
        - port: 5432
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
      ports:
        - port: 443
          protocol: TCP
YAML
postgres_yaml p18-04-dt dt-db > dt-postgres.yaml
run <<'CMD'
kubectl -n p18-04-dt get secret -o name
kubectl apply -f dt-netpol.yaml -f dt-postgres.yaml
CMD

cat >dt-apiserver.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: apiserver
  namespace: p18-04-dt
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: apiserver
  namespace: p18-04-dt
  labels:
    app.kubernetes.io/name: apiserver
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: apiserver
  template:
    metadata:
      labels:
        app.kubernetes.io/name: apiserver
    spec:
      serviceAccountName: apiserver
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $DT_IMG
          env:
            - name: DT_DATASOURCE_URL
              value: jdbc:postgresql://postgres:5432/dtrack
          envFrom:
            - secretRef:
                name: dt-app
          ports:
            - containerPort: 8080
              name: http
            - containerPort: 9000
              name: mgmt
          startupProbe:
            httpGet:
              path: /health/started
              port: mgmt
            periodSeconds: 5
            failureThreshold: 80
          readinessProbe:
            httpGet:
              path: /health/ready
              port: mgmt
            periodSeconds: 10
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 250m
              memory: 1Gi
            limits:
              memory: 2Gi
          volumeMounts:
            - name: data
              mountPath: /data
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: apiserver
  namespace: p18-04-dt
spec:
  selector:
    app.kubernetes.io/name: apiserver
  ports:
    - name: http
      port: 8080
      targetPort: http
YAML
step 'the API server, with the baseline; it runs its migrations and mirrors the KEV and EPSS feeds on first start'
run <<'CMD'
kubectl apply -f dt-apiserver.yaml
CMD
run <<'CMD'
waitfor p18-04-dt deploy/postgres 300; waitfor p18-04-dt deploy/apiserver 600
CMD
dtdiag() { kubectl -n p18-04-dt get pods -o wide 2>&1 | tail -5; kubectl -n p18-04-dt logs deploy/apiserver --tail=15 2>&1 | cut -c1-220; }
kubectl -n p18-04-dt rollout status deploy/apiserver --timeout=1s >/dev/null 2>&1 || dtdiag

DT_PORT=18080
pf p18-04-dt apiserver $DT_PORT 8080
dt() { local m=$1 p=$2; shift 2; curl -sS -m 120 -X "$m" -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT$p" "$@"; }
dtkey() { local m=$1 p=$2; shift 2; curl -sS -m 120 -X "$m" -H "X-Api-Key: $DT_KEY" "http://127.0.0.1:$DT_PORT$p" "$@"; }

step 'log in as the default admin, change its password at once, and mint an API key for the pipeline'
DT_ADMIN_PW=$(rand 12)
run <<'CMD'
curl -sS -m 60 -o /dev/null -w 'default login: HTTP %{http_code}\n' -X POST "http://127.0.0.1:$DT_PORT/api/v1/user/login" -d username=admin -d password=admin
curl -sS -m 60 -o /dev/null -w 'force change password: HTTP %{http_code}\n' -X POST "http://127.0.0.1:$DT_PORT/api/v1/user/forceChangePassword" -d username=admin -d password=admin -d newPassword="$DT_ADMIN_PW" -d confirmPassword="$DT_ADMIN_PW"
curl -sS -m 60 -o /dev/null -w 'old password after the change: HTTP %{http_code}\n' -X POST "http://127.0.0.1:$DT_PORT/api/v1/user/login" -d username=admin -d password=admin
DT_TOKEN=$(curl -sS -m 60 -X POST "http://127.0.0.1:$DT_PORT/api/v1/user/login" -d username=admin -d password="$DT_ADMIN_PW")
echo "new password login: token of ${#DT_TOKEN} characters"
dt GET /api/v1/version | jq -r '"Dependency-Track \(.version), built \(.timestamp)"'
CMD
run <<'CMD'
dt POST /api/v2/service-accounts -H 'Content-Type: application/json' -d '{"name": "ci-pipeline"}' -o /dev/null -w 'create service account svc:ci-pipeline: HTTP %{http_code}\n'
for perm in BOM_UPLOAD PROJECT_CREATION_UPLOAD; do dt POST "/api/v1/permission/$perm/user/svc:ci-pipeline" -o /dev/null -w "grant $perm: HTTP %{http_code}\n"; done
DT_KEY=$(dt POST /api/v2/service-accounts/ci-pipeline/api-keys -H 'Content-Type: application/json' -d '{"comment": "lab", "expires_in_days": 1}' | jq -r '.key')
echo "API key of ${#DT_KEY} characters, expires in 1 day"
dt GET /api/v2/service-accounts/ci-pipeline | jq -c '{permissions}'
CMD

step 'turn on the OSV source for the two ecosystems the SBOMs use, and mirror it'
cat >osv-config.json <<'JSON'
{"config": {"enabled": true, "aliasSyncEnabled": true, "incrementalMirroringEnabled": true, "dataUrl": "https://storage.googleapis.com/osv-vulnerabilities", "ecosystems": ["Go", "PyPI"]}}
JSON
run <<'CMD'
curl -sS -m 60 -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT/api/v2/extension-points" | jq -c '.items // . | map(.name?) '
curl -sS -m 60 -o /dev/null -w 'update OSV config: HTTP %{http_code}\n' -X PUT -H "Authorization: Bearer $DT_TOKEN" -H 'Content-Type: application/json' -d @osv-config.json "http://127.0.0.1:$DT_PORT/api/v2/extension-points/vuln-data-source/extensions/osv/config"
curl -sS -m 60 -o /dev/null -w 'mirror now: HTTP %{http_code}\n' -X POST -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT/api/v2/vuln-data-sources/osv/mirror-runs"
for i in $(seq 1 60); do s=$(curl -sS -m 30 -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT/api/v2/vuln-data-sources/osv/mirror-runs/latest" | jq -r '.status'); [ "$s" = COMPLETED ] || [ "$s" = FAILED ] && break; sleep 10; done
echo "OSV mirror run: $s"
for src in cisa enisa; do curl -sS -m 30 -o /dev/null -w "mirror KEV $src: HTTP %{http_code}\n" -X POST -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT/api/v2/kev-data-sources/$src/mirror-runs"; done
for src in cisa enisa; do for i in $(seq 1 30); do s=$(curl -sS -m 30 -H "Authorization: Bearer $DT_TOKEN" "http://127.0.0.1:$DT_PORT/api/v2/kev-data-sources/$src/mirror-runs/latest" | jq -r '.status'); [ "$s" = COMPLETED ] || [ "$s" = FAILED ] && break; sleep 5; done; echo "KEV source $src: $s"; done
CMD

step 'upload the two SBOMs with the API key, the way a pipeline would'
run <<'CMD'
for p in "catalog store/catalog.cdx.json" "ml-tracking store/ml-tracking.cdx.json"; do set -- $p
  r=$(dtkey POST /api/v1/bom -F "projectName=$1" -F projectVersion=main -F autoCreate=true -F "bom=@$2" -w ' HTTP %{http_code}')
  echo "upload $1: HTTP ${r##* HTTP }"; [ "${r##* HTTP }" = 200 ] || echo "$r" | cut -c1-200
done
for i in $(seq 1 60); do c=$(dt GET "/api/v1/project?name=catalog" | jq -r '.[0].uuid // empty'); [ -n "$c" ] && break; sleep 2; done
dt GET /api/v1/project | jq -r '.[] | "\(.name) \(.version // "-")"'
CMD

step 'the findings, with CVSS, EPSS and KEV as Dependency-Track stores them'
run <<'CMD'
for pr in catalog ml-tracking; do
  U=$(dt GET "/api/v1/project/lookup?name=$pr&version=main" | jq -r '.uuid')
  for i in $(seq 1 40); do cnt=$(dt GET "/api/v1/finding/project/$U" | jq 'length' 2>/dev/null); [ "${cnt:-0}" -gt 0 ] && break; sleep 5; done
  echo "== $pr: ${cnt:-0} findings"
  dt GET "/api/v1/finding/project/$U" | jq -r '.[] | [.component.name, .component.version, .vulnerability.vulnId, .vulnerability.severity, (.vulnerability.cvssV3BaseScore // .vulnerability.cvssV4Score // "n/a"), (.vulnerability.epssScore // "n/a"), (.vulnerability.isKev // "n/a")] | @tsv' | column -t -s "$(printf '\t')"
done
CMD

step 'delete the Dependency-Track namespace before DefectDojo needs the memory'
run <<'CMD'
kubectl delete ns p18-04-dt --wait=true --timeout=180s
CMD
for p in $PF_PIDS; do kill "$p" >/dev/null 2>&1; done; PF_PIDS=""

echo "# elapsed ${SECONDS}s"
echo '## part 9: DefectDojo, on the same kind cluster'

step 'the namespace at restricted, the secrets, a default-deny policy, PostgreSQL and Valkey'
DD_DJANGO='defectdojo/defectdojo-django:3.6.0@sha256:58dffbbc1bd9985b090a2366dfedd331fddf0128f7730fb4190ceaff2cd3b71d' # 3.6.0
DD_NGINX='defectdojo/defectdojo-nginx:3.6.0@sha256:26e6f63cdfcaa9602e0045cbb88cd101b8dcc56ce3d6a218910912d9d60527c0' # 3.6.0
VALKEY='valkey/valkey:9.1.2-alpine@sha256:48332870af354a799964c0012ae1194a0bf2bf894eb508f945810596dc2d8d11' # 9.1.2-alpine
DD_ADMIN_PW=$(rand 12)
DD_DB_PW=$(rand 16)
run <<'CMD'
psa p18-04-dd | kubectl apply -f -
CMD
kubectl -n p18-04-dd create secret generic dd-db --from-literal=POSTGRES_DB=defectdojo --from-literal=POSTGRES_USER=defectdojo --from-literal=POSTGRES_PASSWORD="$DD_DB_PW" >/dev/null
kubectl -n p18-04-dd create secret generic dd-app \
  --from-literal=DD_DATABASE_URL="postgresql://defectdojo:$DD_DB_PW@postgres:5432/defectdojo" \
  --from-literal=DD_SECRET_KEY="$(rand 32)" --from-literal=DD_CREDENTIAL_AES_256_KEY="$(rand 16)" \
  --from-literal=DD_ADMIN_USER=admin --from-literal=DD_ADMIN_PASSWORD="$DD_ADMIN_PW" >/dev/null
netpol_yaml p18-04-dd > dd-netpol.yaml
cat >>dd-netpol.yaml <<'YAML'
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-valkey
  namespace: p18-04-dd
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: valkey
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector: {}
      ports:
        - port: 6379
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-defectdojo-egress
  namespace: p18-04-dd
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/part-of: defectdojo
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: postgres
      ports:
        - port: 5432
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: valkey
      ports:
        - port: 6379
YAML
postgres_yaml p18-04-dd dd-db > dd-postgres.yaml
cat >dd-valkey.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: valkey
  namespace: p18-04-dd
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: valkey
  namespace: p18-04-dd
  labels:
    app.kubernetes.io/name: valkey
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: valkey
  template:
    metadata:
      labels:
        app.kubernetes.io/name: valkey
    spec:
      serviceAccountName: valkey
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $VALKEY
          args: ["--save", "", "--appendonly", "no"]
          ports:
            - containerPort: 6379
              name: valkey
          readinessProbe:
            exec:
              command: ["valkey-cli", "ping"]
            periodSeconds: 3
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: data
              mountPath: /data
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: valkey
  namespace: p18-04-dd
spec:
  selector:
    app.kubernetes.io/name: valkey
  ports:
    - port: 6379
      targetPort: valkey
YAML
run <<'CMD'
kubectl -n p18-04-dd get secret -o name
kubectl apply -f dd-netpol.yaml -f dd-postgres.yaml -f dd-valkey.yaml
CMD
run <<'CMD'
waitfor p18-04-dd deploy/postgres 300; waitfor p18-04-dd deploy/valkey 300
CMD

# One container spec shared by the initializer and the web pod's uwsgi: the
# Django image, the baseline, and the three writable paths.
dd_env='          envFrom:
            - secretRef:
                name: dd-app
          env:
            - name: DD_DEBUG
              value: "False"
            - name: DD_ALLOWED_HOSTS
              value: "*"
            - name: DD_CELERY_BROKER_URL
              value: redis://valkey:6379/0
            - name: DD_CACHE_URL
              value: redis://valkey:6379/1
            - name: DD_DATABASE_READINESS_TIMEOUT
              value: "120"
            - name: DD_UWSGI_MAX_FD
              value: "4096"
            - name: DD_UWSGI_NUM_OF_PROCESSES
              value: "2"
            - name: DD_UWSGI_NUM_OF_THREADS
              value: "2"
            - name: DD_HASHCODE_FIELDS_PER_SCANNER
              value: '"'"'{"Anchore Grype": ["vulnerability_ids", "component_name", "component_version"], "Trivy Scan": ["vulnerability_ids", "component_name", "component_version"]}'"'"''
cat >dd-app.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: defectdojo
  namespace: p18-04-dd
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: Job
metadata:
  name: defectdojo-init
  namespace: p18-04-dd
  labels:
    app.kubernetes.io/part-of: defectdojo
spec:
  backoffLimit: 2
  template:
    metadata:
      labels:
        app.kubernetes.io/name: defectdojo-init
        app.kubernetes.io/part-of: defectdojo
    spec:
      restartPolicy: OnFailure
      serviceAccountName: defectdojo
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1337
        fsGroup: 1337
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $DD_DJANGO
          command: ["/wait-for-it.sh", "postgres:5432", "-t", "120", "--", "/entrypoint-initializer.sh"]
$dd_env
            - name: DD_INITIALIZE
              value: "true"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 250m
              memory: 512Mi
            limits:
              memory: 1536Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: defectdojo
  namespace: p18-04-dd
  labels:
    app.kubernetes.io/name: defectdojo
    app.kubernetes.io/part-of: defectdojo
spec:
  replicas: 1
  progressDeadlineSeconds: 420
  selector:
    matchLabels:
      app.kubernetes.io/name: defectdojo
  template:
    metadata:
      labels:
        app.kubernetes.io/name: defectdojo
        app.kubernetes.io/part-of: defectdojo
    spec:
      serviceAccountName: defectdojo
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1337
        fsGroup: 1337
        seccompProfile:
          type: RuntimeDefault
      initContainers:
        - name: nginx-etc
          image: $DD_NGINX
          command: ["sh", "-c", "cp -R /etc/nginx/. /nginx-etc/"]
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
              memory: 64Mi
          volumeMounts:
            - name: nginx-etc
              mountPath: /nginx-etc
      containers:
        - name: uwsgi
          image: $DD_DJANGO
          command: ["/wait-for-it.sh", "postgres:5432", "-t", "120", "--", "/entrypoint-uwsgi.sh"]
$dd_env
            - name: DD_INITIALIZE
              value: "false"
          ports:
            - containerPort: 3031
              name: uwsgi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 250m
              memory: 1Gi
            limits:
              memory: 3Gi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: media
              mountPath: /app/media
            - name: run
              mountPath: /run/defectdojo
        - name: nginx
          image: $DD_NGINX
          env:
            - name: DD_UWSGI_HOST
              value: 127.0.0.1
            - name: DD_UWSGI_PORT
              value: "3031"
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /login?force_login_form&next=/
              port: http
            periodSeconds: 10
            failureThreshold: 30
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: nginx-etc
              mountPath: /etc/nginx
            - name: nginx-cache
              mountPath: /var/cache/nginx
            - name: nginx-log
              mountPath: /var/log/nginx
            - name: media
              mountPath: /usr/share/nginx/html/media
            - name: run
              mountPath: /run/defectdojo
      volumes:
        - name: tmp
          emptyDir: {}
        - name: media
          emptyDir: {}
        - name: run
          emptyDir: {}
        - name: nginx-etc
          emptyDir: {}
        - name: nginx-cache
          emptyDir: {}
        - name: nginx-log
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: defectdojo
  namespace: p18-04-dd
spec:
  selector:
    app.kubernetes.io/name: defectdojo
  ports:
    - name: http
      port: 8080
      targetPort: http
YAML
step 'the initializer runs the migrations and creates the admin; the web pod, with nginx beside uwsgi, follows'
run <<'CMD'
kubectl apply -f dd-app.yaml
CMD
run <<'CMD'
kubectl -n p18-04-dd wait --for=condition=complete job/defectdojo-init --timeout=900s; waitfor p18-04-dd deploy/defectdojo 420
CMD
ddavail=$(kubectl -n p18-04-dd get deploy defectdojo -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
if [ "${ddavail:-0}" != 1 ]; then
  echo '--- diagnostics: DefectDojo did not come up'
  kubectl -n p18-04-dd get pods 2>&1 | tail -8
  kubectl -n p18-04-dd logs job/defectdojo-init --tail=10 2>&1 | cut -c1-200
  kubectl -n p18-04-dd get pod -l app.kubernetes.io/name=defectdojo -o jsonpath='{range .items[0].status.containerStatuses[*]}{.name} restarts={.restartCount} last={.lastState.terminated.reason} exit={.lastState.terminated.exitCode}{"\n"}{end}' 2>&1
  for c in nginx-etc uwsgi nginx; do echo "--- $c"; kubectl -n p18-04-dd logs deploy/defectdojo -c $c --tail=25 2>&1 | cut -c1-200; done
  echo "--- uwsgi, previous"; kubectl -n p18-04-dd logs deploy/defectdojo -c uwsgi --previous --tail=25 2>&1 | cut -c1-200
  kubectl -n p18-04-dd get events --sort-by=.lastTimestamp 2>&1 | tail -12 | cut -c1-220
fi

DD_PORT=18081
pf p18-04-dd defectdojo $DD_PORT 8080
dojo() { local m=$1 p=$2; shift 2; curl -sS -m 180 -X "$m" -H "Authorization: Token $DD_TOKEN" "http://127.0.0.1:$DD_PORT$p" "$@"; }
DD_TOKEN=$(curl -sS -m 60 -X POST "http://127.0.0.1:$DD_PORT/api/v2/api-token-auth/" -H 'Content-Type: application/json' -d "{\"username\": \"admin\", \"password\": \"$DD_ADMIN_PW\"}" | jq -r '.token')

step 'log in through the API, turn deduplication on, and set the SLA windows to the internet-facing row of the table'
run <<'CMD'
echo "token of ${#DD_TOKEN} characters"
dojo GET /api/v2/system_settings/ | jq -c '.results[0] | {enable_deduplication, delete_duplicates, max_dupes}'
dojo PATCH "/api/v2/system_settings/$(dojo GET /api/v2/system_settings/ | jq -r '.results[0].id')/" -H 'Content-Type: application/json' -d '{"enable_deduplication": true}' | jq -c '{enable_deduplication}'
dojo GET /api/v2/sla_configurations/ | jq -c '.results[] | {id, name, critical, high, medium, low}'
dojo PATCH "/api/v2/sla_configurations/$(dojo GET /api/v2/sla_configurations/ | jq -r '.results[0].id')/" -H 'Content-Type: application/json' -d '{"critical": 7, "high": 14, "medium": 30, "low": 90}' | jq -c '{name, critical, high, medium, low}'
CMD

step 'an organization, an asset (a "product" in the API), and an owner for it'
# DefectDojo 3.6.0 registers no roles or product_members endpoint in the open-source
# build (dojo/urls.py moves them to Pro), so the owner is set through the asset's
# team_manager and technical_contact fields. An earlier run called them and got 404.
run <<'CMD'
PT=$(dojo POST /api/v2/product_types/ -H 'Content-Type: application/json' -d '{"name": "Bookstore platform"}' | jq -r '.id')
OWNER=$(dojo POST /api/v2/users/ -H 'Content-Type: application/json' -d "{\"username\": \"storefront-owner\", \"email\": \"storefront-owner$(printf '\100')example.test\", \"password\": \"$(openssl rand -hex 16)A1!\"}" | jq -rc '.id // .')
PROD=$(dojo POST /api/v2/products/ -H 'Content-Type: application/json' -d "{\"name\": \"node-fixture\", \"description\": \"stands in for the storefront\", \"prod_type\": $PT, \"team_manager\": $OWNER, \"technical_contact\": $OWNER}" | jq -r '.id')
dojo GET "/api/v2/products/$PROD/" | jq -c '{name, prod_type, team_manager, technical_contact, sla_configuration}'
echo "$PT $OWNER $PROD" > ids.txt
CMD

step 'a Trivy report of the same SBOM, and the Grype report; import Grype first, with the findings dated 40 days ago'
run <<'CMD'
trivy sbom --quiet --format json --scanners vuln store/node-fixture.cdx.json > out/trivy-node.json
grype sbom:store/node-fixture.cdx.json --by-cve -q -o json > out/grype-node.json
echo "trivy: $(jq '[.Results[]?.Vulnerabilities[]?] | length' out/trivy-node.json) findings, grype: $(jq '.matches | length' out/grype-node.json) findings"
CMD
import() { # SCAN_TYPE FILE TEST_TITLE [extra curl -F args]
  local st=$1 f=$2 t=$3; shift 3
  dojo POST /api/v2/import-scan/ -F "scan_type=$st" -F "file=@$f" -F product_name=node-fixture -F product_type_name='Bookstore platform' \
    -F engagement_name=main -F auto_create_context=true -F "test_title=$t" -F deduplication_execution_mode=sync "$@"
}
run <<'CMD'
import "Anchore Grype" out/grype-node.json grype -F "scan_date=$(daysago 40)" | jq -c '{test, imported: .statistics.after.total.total, active: .statistics.after.total.active}'
CMD
run <<'CMD'
dojo GET '/api/v2/findings/?limit=50' | jq -r '.results[] | [.title, .severity, .active, .duplicate, (.epss_score // "n/a"), (.known_exploited // "n/a"), (.sla_days_remaining // "n/a")] | @tsv' | column -t -s "$(printf '\t')"
CMD

step 'import the Trivy report into the same asset: does a second tool deduplicate against the first?'
run <<'CMD'
import "Trivy Scan" out/trivy-node.json trivy | jq -c '{test}'
echo "originals: $(dojo GET '/api/v2/findings/?duplicate=false&limit=100' | jq '.count'), duplicates: $(dojo GET '/api/v2/findings/?duplicate=true&limit=100' | jq '.count')"
echo "vulnerability ids Grype reports for each match:"; jq -r '.matches[] | [.vulnerability.id, ([.relatedVulnerabilities[]?.id] | join(","))] | @tsv' out/grype-node.json | column -t -s "$(printf '\t')"
echo "vulnerability ids Trivy reports:"; jq -r '.Results[]?.Vulnerabilities[]? | .VulnerabilityID' out/trivy-node.json
CMD

step 'the hash covers every id a tool reports, so make the ids match: Grype again, with its related ids removed'
run <<'CMD'
jq 'del(.matches[].relatedVulnerabilities)' out/grype-node.json > out/grype-node-ids.json
import "Anchore Grype" out/grype-node-ids.json grype-ids | jq -c '{test}'
echo "originals: $(dojo GET '/api/v2/findings/?duplicate=false&limit=100' | jq '.count'), duplicates: $(dojo GET '/api/v2/findings/?duplicate=true&limit=100' | jq '.count')"
dojo GET '/api/v2/findings/?duplicate=true&limit=50' | jq -r '.results[] | [.title, .severity, .active, .duplicate] | @tsv' | column -t -s "$(printf '\t')"
CMD

step 'import the Grype report again into a second test: the same tool, the same findings'
run <<'CMD'
import "Anchore Grype" out/grype-node.json grype-again | jq -c '{test}'
echo "findings: $(dojo GET '/api/v2/findings/?limit=1' | jq '.count'), duplicates: $(dojo GET '/api/v2/findings/?duplicate=true&limit=1' | jq '.count')"
CMD

step 'the override is merged: scan the fixed SBOM and reimport it into the Grype test, closing what it no longer reports'
run <<'CMD'
syft dir:fix-override -q -o cyclonedx-json=out/node-override.cdx.json
grype sbom:out/node-override.cdx.json --by-cve -q -o json > out/grype-node-fixed.json
echo "fixed SBOM: $(jq '.matches | length' out/grype-node-fixed.json) findings"
TEST=$(dojo GET '/api/v2/tests/?title=grype&limit=5' | jq -r '[.results[] | select(.title == "grype")][0].id')
dojo POST /api/v2/reimport-scan/ -F scan_type="Anchore Grype" -F "file=@out/grype-node-fixed.json" -F "test=$TEST" -F close_old_findings=true -F deduplication_execution_mode=sync | jq -c '{active_before: .statistics.before.total.active, closed: .statistics.delta.closed.total.is_mitigated, active_after: .statistics.after.total.active}'
dojo GET "/api/v2/findings/?test=$TEST&limit=50" | jq -r '.results[] | [.title, .severity, .active, .is_mitigated] | @tsv' | column -t -s "$(printf '\t')"
CMD

step 'clean up: both namespaces'
run <<'CMD'
kubectl delete ns p18-04-dd --ignore-not-found --wait=false
CMD
echo '## done'
if [ -n "${LAB_SUMMARY:-}" ]; then
  {
    echo "findings ranked: $(jq length findings.json 2>/dev/null)"
    echo "findings past their window in the ledger check: see step output"
  } >> "$LAB_SUMMARY"
fi
