#!/usr/bin/env bash
# Chapter 18.04, the fix for the ML tracking finding. No cluster.
#
# Run from anywhere inside a checkout with full git history. Its output is
# appended to the chapter's transcript as steps 20a to 20c. It installs
# pip-audit at the release and hashes that labs/18-04.sh pins, then
#   * audits the tracker's requirements.txt as it was when 18-04 was recorded
#     (read with git show), which must still report CVE-2026-53995 and
#     CVE-2026-150441 and exit 1;
#   * audits the file in the tree;
#   * audits the file in the tree again, ignoring exactly the one advisory that
#     .trivyignore.yaml accepts, and only while that entry has not expired.
# It creates one temporary directory and deletes it. Nothing reaches a cloud:
# the outbound traffic is to the package index and the advisory feeds.
set +e

run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAIL: $*" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
LAB="$REPO/full-guide/examples/security-lab/labs/18-04.sh"
REQ=full-guide/examples/bookstore/ml/tracking/requirements.txt
OLD_AT=f642abb0df348f62dfb4547432a9826c972d4c52
ACCEPTED=CVE-2026-137940
[ -f "$REPO/$REQ" ] && [ -f "$REPO/.trivyignore.yaml" ] || fail "not in the repository: $REPO"

work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT
cd "$work" || exit 1
git -C "$REPO" show "$OLD_AT:$REQ" >old.txt || fail "no history for $OLD_AT; clone the repository in full"
cp "$REPO/$REQ" new.txt

# The same hashed pin set as step 1 of the lab, read from its script.
sed -n "/^cat >pip-audit-requirements.txt <<'REQ'\$/,/^REQ\$/p" "$LAB" | sed '1d;$d' >pip-audit-requirements.txt
grep -q '^pip-audit==' pip-audit-requirements.txt || fail "no pip-audit pin in $LAB"
python3 -m venv venv &&
  venv/bin/pip install -q --require-hashes --no-deps -r pip-audit-requirements.txt ||
  fail "pip-audit did not install"
export PATH="$work/venv/bin:$PATH"
export REPO REQ OLD_AT ACCEPTED

# pip-audit's table without its warnings; sets rc to pip-audit's exit code.
audit() { pip-audit -r "$1" --no-deps --disable-pip --progress-spinner off "${@:2}" 2>&1 | grep -v '^WARNING'; return "${PIPESTATUS[0]}"; }
declare -f audit >/dev/null || fail "no audit function"

echo "## step 20a: the tracking requirements as recorded, read from git history"
run <<'CMD'
pip-audit --version
git -C "$REPO" show "${OLD_AT:0:8}:$REQ" >old.txt
pip-audit -r old.txt --no-deps --disable-pip --progress-spinner off 2>&1 | grep -v '^WARNING'; echo "exit=${PIPESTATUS[0]}"
CMD
out=$(audit old.txt); rc=$?
[ "$rc" = 1 ] && grep -q CVE-2026-53995 <<<"$out" && grep -q CVE-2026-150441 <<<"$out" ||
  fail "the old file no longer reports both mlflow CVEs (exit $rc)"

echo "## step 20b: the tracking requirements in the tree"
cp new.txt requirements.txt
run <<'CMD'
diff <(grep '^mlflow' old.txt) <(grep '^mlflow' requirements.txt)
CMD
run <<'CMD'
pip-audit -r requirements.txt --no-deps --disable-pip --progress-spinner off 2>&1 | grep -v '^WARNING'; echo "exit=${PIPESTATUS[0]}"
CMD
out=$(audit requirements.txt); rc=$?
grep -qE 'CVE-2026-(53995|150441)' <<<"$out" && fail "the tree still has an mlflow CVE"

echo "## step 20c: accept the one finding that has no fix, until its registry entry expires"
run <<'CMD'
awk -v id="$ACCEPTED" '$0 == "  - id: " id {p=1} p {print} p && /expired_at:/ {exit}' "$REPO/.trivyignore.yaml" | cut -c1-78
CMD
until=$(awk -v id="$ACCEPTED" '$0 == "  - id: " id {p=1} p && /expired_at:/ {print $2; exit}' "$REPO/.trivyignore.yaml")
[[ "$until" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]] || fail "no expiry for $ACCEPTED in the registry"
[[ "$(date -u +%F)" < "$until" ]] || fail "the acceptance of $ACCEPTED expired on $until"
export until
run <<'CMD'
[[ "$(date -u +%F)" < "$until" ]] && echo "accepted until $until"
pip-audit -r requirements.txt --no-deps --disable-pip --progress-spinner off --ignore-vuln "$ACCEPTED" 2>&1 | grep -v '^WARNING'; echo "exit=${PIPESTATUS[0]}"
CMD
audit requirements.txt --ignore-vuln "$ACCEPTED" >/dev/null || fail "findings left beside $ACCEPTED"
echo '## done'
