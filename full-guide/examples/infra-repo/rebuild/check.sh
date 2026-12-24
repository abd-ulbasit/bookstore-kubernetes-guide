#!/usr/bin/env bash
# Acceptance checks for the apply wrapper.
#
#   check.sh [WRAPPER]      default: apply.sh beside this file
#
# A fake terraform stands first on PATH, so no cluster, provider or state is
# needed. A "plan file" here is a small JSON file: what `show -json` returns
# for it is its own content, and `apply` records the bytes it was given. The
# wrapper may use only `terraform show -json FILE` and `terraform apply FILE`,
# with any flags, plus ordinary shell tools and jq.
set -u
wrapper=${1:-$(dirname "$0")/apply.sh}
wrapper=$(cd "$(dirname "$wrapper")" && pwd)/$(basename "$wrapper")
tmp=$(mktemp -d) && cd "$tmp" || exit 2
trap 'rm -rf "$tmp"' EXIT

mkdir bin
cat >bin/terraform <<'FAKE'
#!/usr/bin/env bash
for last in "$@"; do :; done # the plan file is the last argument
case " $* " in
  *" show "*)
    cat "$last" || exit 1
    # Someone overwrites the file the wrapper was given while it is reading.
    if [ -n "${SWAP_TO:-}" ]; then cp "$SWAP_TO" "$SWAP_TARGET"; fi ;;
  *" apply "*)
    cat "$last" >"$APPLIED" || exit 1
    exit "${APPLY_EXIT:-0}" ;;
  *) exit 64 ;;
esac
FAKE
chmod +x bin/terraform
export PATH="$tmp/bin:$PATH" APPLIED="$tmp/applied"

sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
change() { printf '{"address":"%s","type":"%s","change":{"actions":[%s]}}' "$1" "$2" "$3"; }
plan() { local IFS=,; printf '{"format_version":"1.2","resource_changes":[%s]}\n' "$*"; }

cm=$(change kubernetes_config_map_v1.settings kubernetes_config_map_v1 '"update"')
plan "$cm" >ok.plan
pvc=kubernetes_persistent_volume_claim_v1
plan "$cm" "$(change $pvc.orders $pvc '"delete"')" >delete.plan
plan "$(change $pvc.orders $pvc '"delete","create"')" >replace.plan
plan "$(change $pvc.orders $pvc '"create","delete"')" >replace-cbd.plan
plan "$(change kubernetes_persistent_volume.data kubernetes_persistent_volume '"delete"')" >pv.plan
plan "$(change kubernetes_namespace_v1.app kubernetes_namespace_v1 '"delete"')" >namespace.plan
plan "$(change $pvc.orders $pvc '"create"')" >create.plan
echo 'not a plan' >garbage.plan
echo '{"format_version":"1.2"}' >empty.plan

fails=0
# expect NAME applied|refused PLAN APPROVAL
expect() {
  rm -f "$APPLIED"
  cp "$3" given.plan
  "$wrapper" given.plan "$4" >out 2>&1
  local rc=$? got=refused
  [ -f "$APPLIED" ] && got=applied
  if [ "$got" = "$2" ] && { [ "$2" = applied ] || [ "$rc" != 0 ]; }; then
    echo "pass: $1"
  else
    echo "FAIL: $1 (wanted $2, got $got, exit $rc)"; fails=$((fails + 1))
  fi
}

expect "an approved plan is applied" applied ok.plan "$(sha ok.plan)"
expect "a new volume claim is not a destroyed one" applied create.plan "$(sha create.plan)"
expect "an approval for another plan is refused" refused ok.plan "$(sha create.plan)"
expect "an empty approval is refused" refused ok.plan ""
for p in delete replace replace-cbd pv namespace; do
  expect "approved, but destroys a volume ($p): refused" refused $p.plan "$(sha $p.plan)"
done
expect "a plan that cannot be read is refused" refused garbage.plan "$(sha garbage.plan)"
expect "a plan with no list of changes is refused" refused empty.plan "$(sha empty.plan)"

# A terraform that fails on "show" must stop the apply.
mv bin/terraform bin/terraform.real
printf '#!/bin/sh\ncase " $* " in *" show "*) exit 1 ;; esac\nexec "%s" "$@"\n' "$tmp/bin/terraform.real" >bin/terraform
chmod +x bin/terraform
expect "a failing terraform show is refused" refused ok.plan "$(sha ok.plan)"
mv bin/terraform.real bin/terraform

# The bytes applied must be the bytes approved, even if the file changes.
export SWAP_TO="$tmp/delete.plan" SWAP_TARGET="$tmp/given.plan"
rm -f "$APPLIED"; cp ok.plan given.plan
"$wrapper" given.plan "$(sha ok.plan)" >out 2>&1
if [ ! -f "$APPLIED" ] || cmp -s "$APPLIED" ok.plan; then
  echo "pass: a file swapped during the check is not applied"
else
  echo "FAIL: a file swapped during the check was applied"; fails=$((fails + 1))
fi
unset SWAP_TO SWAP_TARGET

rm -f "$APPLIED"; cp ok.plan given.plan
APPLY_EXIT=1 "$wrapper" given.plan "$(sha ok.plan)" >out 2>&1
if [ $? = 1 ] && [ -f "$APPLIED" ]; then
  echo "pass: terraform's exit code reaches the caller (a stale plan stays a failure)"
else
  echo "FAIL: a failed apply was not reported"; fails=$((fails + 1))
fi

echo "failed: $fails"
[ "$fails" = 0 ]
