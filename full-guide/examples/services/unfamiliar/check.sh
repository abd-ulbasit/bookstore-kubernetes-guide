#!/usr/bin/env bash
# Check your work. The shipped programs next to this script are the baseline:
# work on a copy (cp -R unfamiliar ~/unfamiliar-work) and leave them as they are.
#
#   check.sh N DIR           N is 3, 4, 5 or 6; DIR is your copy. Passes when the
#                            existing tests are untouched, the change is small,
#                            and the hidden test of the program passes.
#   check.sh verdicts FILE   FILE has four lines such as "1 accept" or "2 reject".
#                            A hidden test decides each patch.
#   check.sh own DIR         check the seventh program you wrote (see README.md).
#
# Hidden tests stay in sealed/ as base64. Decoding one gives the answer away.
# LAB_SHOW=1 prints the output of a failing hidden test.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
MAX_LINES=20

fail() { echo "FAIL: $1"; exit 1; }
# Under the home directory, because Colima shares nothing else with its VM.
tmp=$(mktemp -d "$HOME/.p20-06-check.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT

fresh() { rm -rf "$tmp/m"; cp -R "$here" "$tmp/m"; }
unseal() { base64 -d < "$here/sealed/$1.b64" > "$2" || fail "cannot read sealed/$1.b64"; }
# gotest DIR PACKAGE: run its tests in the box, quietly unless LAB_SHOW=1.
gotest() {
  local out
  out=$(bash "$here/box.sh" go "$1" go test -race -count=1 "./$2" 2>&1) && return 0
  [ "${LAB_SHOW:-0}" = 1 ] && printf '%s\n' "$out"
  LAST=$out
  return 1
}
# testfails DIR PACKAGE: a test ran and failed. A build error, or a box that did
# not start, is not a failure of the program, so it does not count.
testfails() {
  LAST=""
  ! gotest "$1" "$2" && grep -qE '^ *--- FAIL|^panic:|^fatal error:' <<<"$LAST"
}

program() {
  local n=$1 dir=$2 pkg f base lines=0 changed
  case $n in
    3) pkg=routes ;; 4) pkg=readiness ;; 5) pkg=billing ;; 6) pkg=export ;;
    *) fail "programs 3 to 6 have a hidden test" ;;
  esac
  [ -d "$dir/$pkg" ] || fail "$dir/$pkg is not there"
  for f in "$here/$pkg"/*_test.go; do
    cmp -s "$f" "$dir/$pkg/${f##*/}" || fail "${f##*/} is changed or missing; keep the existing tests as they are"
  done
  for f in "$here/$pkg"/*.go; do
    [ -f "$dir/$pkg/${f##*/}" ] || fail "${f##*/} is missing"
  done
  fresh
  for f in "$dir/$pkg"/*.go; do
    case $f in *_test.go) continue ;; esac
    base=$here/$pkg/${f##*/}
    [ -f "$base" ] || base=/dev/null
    changed=$(diff "$base" "$f" | grep -c '^[<>]')
    lines=$((lines + changed))
    cp "$f" "$tmp/m/$pkg/"
  done
  echo "changed lines, added and removed: $lines (limit $MAX_LINES)"
  [ "$lines" -le "$MAX_LINES" ] || fail "the change is too large; fix the fault and nothing else"
  unseal "program-$n.test" "$tmp/m/$pkg/sealed_test.go"
  if testfails "$tmp/m" "$pkg"; then fail "the hidden test still fails"; fi
  [ -z "$LAST" ] || fail "the hidden test did not run; does your change build, is Docker up, and did you run ./box.sh build?"
  echo PASS
}

verdicts() {
  local file=$1 n said truth right=0
  [ -f "$file" ] || fail "no such file: $file"
  for n in 1 2 3 4; do
    said=$(awk -v n="$n" '$1 == n {print $2; exit}' "$file")
    case $said in accept|reject) ;; *) fail "patch $n needs a line \"$n accept\" or \"$n reject\"" ;; esac
    fresh
    (cd "$tmp/m" && git init -q && git apply "patches/patch-$n.patch") || fail "patch $n does not apply"
    unseal retention.test "$tmp/m/retention/sealed_test.go"
    if testfails "$tmp/m" retention; then truth=reject
    elif [ -z "$LAST" ]; then truth=accept
    else fail "the hidden test did not run for patch $n; is Docker up, and did you run ./box.sh build?"
    fi
    if [ "$said" = "$truth" ]; then
      echo "patch $n: your verdict matches"; right=$((right + 1))
    else
      echo "patch $n: your verdict does not match"
    fi
  done
  echo "$right of 4 verdicts matched"
  [ "$right" = 4 ]
}

# own DIR holds: go.mod, SYMPTOM.md, one package directory "program" with its
# tests, sealed.b64 (your hidden test) and wrong.patch.
own() {
  local dir=$1 f
  for f in go.mod SYMPTOM.md sealed.b64 wrong.patch; do
    [ -s "$dir/$f" ] || fail "$f is missing or empty"
  done
  ls "$dir"/program/*_test.go >/dev/null 2>&1 || fail "program/ has no visible test"
  fresh; rm -rf "$tmp/m"; cp -R "$dir" "$tmp/m"
  gotest "$tmp/m" program || fail "1: the visible tests do not pass"
  base64 -d < "$dir/sealed.b64" > "$tmp/m/program/sealed_test.go" || fail "sealed.b64 is not base64"
  testfails "$tmp/m" program || fail "2: the hidden test must run and fail on the faulty program; it passes, or does not build"
  rm "$tmp/m/program/sealed_test.go"
  (cd "$tmp/m" && git init -q && git apply wrong.patch) || fail "3: wrong.patch does not apply"
  gotest "$tmp/m" program || fail "3: with wrong.patch the visible tests fail, so nobody would merge it"
  base64 -d < "$dir/sealed.b64" > "$tmp/m/program/sealed_test.go"
  testfails "$tmp/m" program || fail "4: the hidden test must run and fail with wrong.patch applied"
  echo "PASS: symptom, visible tests, hidden test and wrong patch all behave"
}

case ${1:-} in
  [3-6]) program "$1" "${2:?your copy of the module}" ;;
  verdicts) verdicts "${2:?a file of verdicts}" ;;
  own) own "${2:?the directory of your program}" ;;
  *) echo "usage: check.sh N DIR | verdicts FILE | own DIR" >&2; exit 2 ;;
esac
