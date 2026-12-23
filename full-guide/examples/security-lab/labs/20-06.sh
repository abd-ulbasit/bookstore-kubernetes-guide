#!/usr/bin/env bash
# Chapter 20.06: changing and reviewing code you did not write. Tier A, with no
# cluster: every program and patch runs in a container on your machine.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote one.
# It builds the image p20-06-box (Go 1.27.5, delve 1.28.0, staticcheck 2026.2),
# pulls a Python 3.14.11 image, both pinned by digest, and works in a temporary
# directory under your home directory. It removes the directory and the Go image
# on exit (LAB_KEEP=1 keeps the image). Nothing reaches a cloud. It needs docker,
# git, about 4 GB of disk and 2 GiB of memory for the engine.
#
# What it shows:
#   1-2    the sandbox; the programs as shipped pass their tests and linters
#   3-10   program 1: follow a symptom, pin behaviour, bisect, blame, delve,
#          fix, and prove that nothing else moved
#   11-13  program 2 (Python): characterize, reproduce, pdb, fix
#   14     the exercise checker, on programs 3 to 6
#   15-16  four patches: all pass the visible tests; a hidden test decides
#   17     a gate for weakened tests and protected paths
#   18     the checker for the program you write yourself
#
# Steps labelled deliberate fail on purpose. Nothing is insecure on purpose.
# The exercise steps print counts only, so this file's transcript gives no
# answer away.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/services/unfamiliar"
[ -f "$SRC/box.sh" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v git >/dev/null 2>&1 || { echo "git is not installed" >&2; exit 2; }

# Under the home directory: Colima shares nothing else with its virtual machine.
WORK=$(mktemp -d "$HOME/.p20-06.XXXXXX") || exit 1
cleanup() {
  rm -rf "$WORK"
  [ "${LAB_KEEP:-0}" = 1 ] || docker rmi p20-06-box >/dev/null 2>&1
}
trap cleanup EXIT
cp -R "$SRC" "$WORK/u" || fail "copy"
U=$WORK/u
cd "$U" || exit 1

# box: run in the Go sandbox on the working copy. rw lets the command write.
# box.sh runs from the clone: code under review can write to the working copy.
box() { bash "$SRC/box.sh" go "$U" "$@"; }
rw() { BOX_RW=1 bash "$SRC/box.sh" go "$U" "$@"; }
py() { bash "$SRC/box.sh" py "$U/batchworker" "$@"; }

echo '## step 1: build the toolbox, then look at what code inside it can reach'
"$SRC/box.sh" build >"$WORK/build.log" 2>&1 || { tail -30 "$WORK/build.log"; fail "the image did not build"; }
docker pull -q "$(sed -n 's/^PYTHON=//p' box.sh)" >/dev/null || fail "could not pull the Python image"
run <<'CMD'
box sh -c 'go version; dlv version | sed -n 1,2p; staticcheck -version; git --version'
py python -V
box sh -c 'id; grep -E "^(CapEff|NoNewPrivs)" /proc/self/status; ls /sys/class/net'
CMD
echo 'Deliberate: a write to the source tree and one to the root filesystem.'
run <<'CMD'
box sh -c 'touch quota/written; touch /etc/written'; echo "exit=$?"
CMD

echo '## step 2: the programs as shipped: format, vet, staticcheck and every test are clean'
run <<'CMD'
box sh -c 'gofmt -l . && go vet ./... && staticcheck ./... && echo "gofmt, go vet, staticcheck: clean"'
BOX_PEAK=1 box go test -race -count=1 ./...
py python -m unittest
CMD

echo '## step 3: program 1. Rebuild its history and check it ends where the shipped files are'
run <<'CMD'
cat quota/SYMPTOM.md
rw bash history.sh hist
box sh -c 'cd hist && git log --oneline'
box sh -c 'for f in quota/*.go; do cmp "$f" "hist/$f" || exit 1; done; echo "the history ends in the shipped files"'
CMD

echo '## step 4: enter at the report the user read, and follow it down'
run <<'CMD'
box go doc ./quota
box go doc ./quota Window
box sh -c 'grep -n "Window(" quota/*.go'
CMD

echo '## step 5: pin what the code does today, odd behaviour included, before changing it'
cat > "$WORK/characterize_test.go" <<'GO'
package quota

import (
	"testing"
	"time"
)

// What the code does now, not what it should do.
func TestCharacterize(t *testing.T) {
	signUp := time.Date(2027, 1, 15, 9, 0, 0, 0, time.UTC)
	m, err := NewMeter(Account{Tenant: "acme", Plan: "free", SignedUp: signUp})
	if err != nil {
		t.Fatal(err)
	}
	now := signUp.Add(time.Hour)
	for _, step := range []struct {
		why   string
		units int
		at    time.Time
		want  bool
	}{
		{"over the limit in one request records nothing", 1001, now, false},
		{"so the whole limit is still free", 1000, now, true},
		{"zero units are accepted when nothing is left", 0, now, true},
		{"before sign-up counts in the first window", 1, signUp.AddDate(0, -3, 0), false},
		{"the first instant of the next window is fresh", 1000, time.Date(2027, 2, 15, 9, 0, 0, 0, time.UTC), true},
	} {
		if got, err := m.Allow("acme", step.units, step.at); err != nil || got != step.want {
			t.Errorf("%s: got %v, %v", step.why, got, err)
		}
	}
}
GO
cp "$WORK/characterize_test.go" "$U/hist/quota/"
run <<'CMD'
box sh -c 'cd hist && go test -count=1 -run Characterize -v ./quota'
CMD

echo '## step 6: reproduce the report as a test. Deliberate: it fails today'
cat > "$WORK/repro_test.go" <<'GO'
package quota

import (
	"testing"
	"time"
)

func TestWindowHasStarted(t *testing.T) {
	signUp := time.Date(2027, 1, 31, 12, 0, 0, 0, time.UTC)
	now := time.Date(2027, 3, 1, 12, 0, 0, 0, time.UTC)
	start, end := Window(signUp, now)
	if start.After(now) || !now.Before(end) {
		t.Fatalf("at %s the window is %s to %s", now.Format("2 Jan"), start.Format("2 Jan"), end.Format("2 Jan"))
	}
}
GO
cp "$WORK/repro_test.go" "$U/repro_test.go.txt"
cp "$WORK/repro_test.go" "$U/hist/quota/"
run <<'CMD'
box sh -c 'cd hist && go test -race -count=1 -run WindowHasStarted ./quota'
CMD
rm "$U/hist/quota/repro_test.go"

echo '## step 7: git bisect run finds the commit. Predict: which of the nine commits after the good one?'
cat > "$U/bisect.sh" <<'SH'
#!/bin/sh
# Exit 0: good. 1 to 124: bad. 125: this commit cannot be tested.
cp ../repro_test.go.txt quota/zz_repro_test.go
if go vet ./quota >/dev/null 2>&1; then
  go test -count=1 -run '^TestWindowHasStarted$' ./quota >/dev/null 2>&1; rc=$?
else
  rc=125
fi
rm quota/zz_repro_test.go
exit $rc
SH
run <<'CMD'
cat bisect.sh
CMD
echo 'The good end is a claim too: test it before trusting it.'
run <<'CMD'
rw sh -c 'cd hist && git checkout -q HEAD~9 && sh ../bisect.sh; echo "exit=$?"; git checkout -q main'
CMD
run <<'CMD'
BOX_PEAK=1 rw sh -c 'cd hist && git bisect start HEAD HEAD~9 && git bisect run sh ../bisect.sh; git bisect log | grep "^# "; git bisect reset' | grep -vE "^(Author|Date):"
CMD

echo '## step 8: git log -S and git blame say when and why a line is there'
# git runs in the box: code under review could have written hist/.git/config.
rename=$(box sh -c "cd hist && git log --format=%h -1 --grep 'rename anchor'")
[ -n "$rename" ] || fail "no rename commit"
export rename
run <<'CMD'
box sh -c 'cd hist && git log --oneline -S lastDay -- quota'
box sh -c 'cd hist && git blame -s -L "/^func Window/,+4" quota/window.go'
echo "every line points at a rename ($rename). Blame the file as it was just before it:"
box sh -c "cd hist && git blame -s -w -L '/^func Window/,+4' $rename~1 -- quota/window.go"
echo 'and follow lines that moved in from another file:'
box sh -c "cd hist && git blame -s -w -C -L '/^func Window/,+4' $rename~1 -- quota/window.go"
CMD

echo '## step 9: stop inside the failing request with delve'
# The line after the call to Window in Usage.
line=$(grep -n 'used := m.used\[bucket{tenant, start}\]' "$U/hist/quota/meter.go" | cut -d: -f1)
[ -n "$line" ] || fail "no breakpoint line"
cat > "$U/hist/quota/zz_usage_test.go" <<'GO'
package quota

import (
	"testing"
	"time"
)

func TestUsageOnFirstMarch(t *testing.T) {
	signUp := time.Date(2027, 1, 31, 12, 0, 0, 0, time.UTC)
	m, err := NewMeter(Account{Tenant: "acme", Plan: "free", SignedUp: signUp})
	if err != nil {
		t.Fatal(err)
	}
	u, err := m.Usage("acme", time.Date(2027, 3, 1, 12, 0, 0, 0, time.UTC))
	t.Log(u.Start.Format("2 Jan"), u.Resets.Format("2 Jan"), err)
}
GO
printf 'break quota/meter.go:%s\ncontinue\nprint start\nprint end\nprint a.SignedUp\nstack 2\ngoroutines\nquit\n' "$line" > "$U/dlv.cmds"
run <<'CMD'
cat dlv.cmds
box sh -c 'cd hist && dlv test ./quota --output /tmp/quota.test --allow-non-terminal-interactive=true -- -test.run "^TestUsageOnFirstMarch\$" < ../dlv.cmds' | sed 's/\x1b\[[0-9;]*m//g'
CMD
rm "$U/hist/quota/zz_usage_test.go"

echo '## step 10: the smallest fix, then proof'
cp "$U/hist/quota/window.go" "$WORK/window.before.go"
sed -i.bak '/^\/\/ boundary is/,$d' "$U/hist/quota/window.go" && rm "$U/hist/quota/window.go.bak"
cat >> "$U/hist/quota/window.go" <<'GO'
// boundary is the start of the window `months` after sign-up. A sign-up day
// that a month does not have becomes that month's last day.
func boundary(signedUp time.Time, months int) time.Time {
	first := time.Date(signedUp.Year(), signedUp.Month()+time.Month(months),
		1, 0, 0, 0, 0, time.UTC)
	lastDay := first.AddDate(0, 1, -1).Day()
	return time.Date(first.Year(), first.Month(), min(signedUp.Day(), lastDay),
		signedUp.Hour(), signedUp.Minute(), signedUp.Second(),
		signedUp.Nanosecond(), time.UTC)
}
GO
cat > "$WORK/month_end_test.go" <<'GO'
package quota

import (
	"testing"
	"time"
)

func TestMonthEndSignUp(t *testing.T) {
	signUp := time.Date(2027, 1, 31, 12, 0, 0, 0, time.UTC)
	start, end := Window(signUp, time.Date(2027, 3, 1, 12, 0, 0, 0, time.UTC))
	if got := start.Format("2 Jan") + " to " + end.Format("2 Jan"); got != "28 Feb to 31 Mar" {
		t.Fatalf("window %s", got)
	}
}
GO
cp "$WORK/month_end_test.go" "$U/hist/quota/"
run <<'CMD'
box sh -c 'cd hist && git diff --stat && go test -race -count=1 -v -run "Characterize|MonthEnd|Window|Limit" ./quota'
box sh -c 'cd hist && go test -count=1 -coverprofile=/tmp/c.out ./quota && go tool cover -func=/tmp/c.out | grep -E "window.go|total"'
CMD
echo 'Deliberate: take the fix out again and the new test must fail, or it tests nothing.'
run <<'CMD'
box sh -c 'cp -r hist /tmp/h && cd /tmp/h && git checkout -q quota/window.go && go test -count=1 -run MonthEnd ./quota'; echo "exit=$?"
CMD
echo 'Mutation by hand: change one comparison and see whether any test notices.'
cat > "$U/mutate.sh" <<'SH'
#!/bin/sh
# Usage: mutate.sh SED_EXPRESSION. Works on a throw-away copy of hist.
cp -r hist /tmp/m && cd /tmp/m || exit 2
sed -i "$1" quota/window.go
grep -q "$2" quota/window.go || { echo "the mutation did not apply"; exit 2; }
if go test -count=1 ./quota >/dev/null 2>&1; then echo "SURVIVED: no test noticed"; else echo "killed: a test failed"; fi
SH
run <<'CMD'
box sh mutate.sh 's/min(signedUp.Day(), lastDay)/min(signedUp.Day(), lastDay-1)/' 'lastDay-1'
box sh mutate.sh 's/signedUp.Year())\*12/signedUp.Year())*11/' '\*11'
CMD
echo 'The second mutant survived: no test crosses a new year. Add the missing test.'
cat > "$WORK/year_test.go" <<'GO'
package quota

import (
	"testing"
	"time"
)

func TestWindowAcrossNewYear(t *testing.T) {
	signUp := time.Date(2027, 12, 15, 9, 0, 0, 0, time.UTC)
	start, _ := Window(signUp, time.Date(2028, 2, 20, 9, 0, 0, 0, time.UTC))
	if got := start.Format("2 Jan 2006"); got != "15 Feb 2028" {
		t.Fatalf("window starts %s", got)
	}
}
GO
cp "$WORK/year_test.go" "$U/hist/quota/"
run <<'CMD'
box sh mutate.sh 's/signedUp.Year())\*12/signedUp.Year())*11/' '\*11'
CMD
echo 'Differential run: the old Window against the new one, over every sign-up day.'
{
  printf 'package quota\n\nimport (\n\t"sort"\n\t"testing"\n\t"time"\n)\n\n'
  sed -n '/^func Window/,/^}/p' "$WORK/window.before.go" | sed 's/^func Window/func oldWindow/; s/boundary(/oldBoundary(/g'
  cat <<'GO'

func oldBoundary(signedUp time.Time, months int) time.Time { return signedUp.AddDate(0, months, 0) }

func TestDifferential(t *testing.T) {
	compared, differ, days := 0, 0, map[int]bool{}
	for d := 1; d <= 31; d++ {
		signUp := time.Date(2027, 1, d, 12, 0, 0, 1, time.UTC)
		for now := signUp; now.Year() < 2029; now = now.Add(12 * time.Hour) {
			a, b := oldWindow(signUp, now)
			c, e := Window(signUp, now)
			compared++
			if !a.Equal(c) || !b.Equal(e) {
				differ++
				days[d] = true
			}
		}
	}
	var list []int
	for d := range days {
		list = append(list, d)
	}
	sort.Ints(list)
	t.Logf("%d instants compared, %d differ, on sign-up days %v", compared, differ, list)
}
GO
} > "$U/hist/quota/zz_differential_test.go"
run <<'CMD'
box sh -c 'cd hist && go test -count=1 -run Differential -v ./quota'
CMD

echo '## step 11: program 2, Python. Pin what a report looks like today'
cat > "$U/batchworker/test_characterize.py" <<'PY'
import unittest

from worker import Job, run_batch


async def model(prompt):
    if prompt == "boom":
        raise ValueError("model refused")
    return prompt


async def save(job_id, answer):
    pass


class Characterize(unittest.IsolatedAsyncioTestCase):
    async def test_today(self):
        jobs = [Job("a", "x"), Job("a", "y"), Job("b", " "), Job("c", "boom")]
        report = await run_batch(jobs, model, save)
        self.assertEqual(report.done, ["a", "a", "c"])  # "c" raised
        self.assertEqual(report.failed, {"b": "empty prompt"})
PY
run <<'CMD'
cat batchworker/SYMPTOM.md
py python -m unittest test_characterize 2>&1 | grep -E "^(Task exception|ValueError|Ran|OK|FAIL)"
CMD

echo '## step 12: reproduce it (deliberate: fails today), then stop in the debugger'
cat > "$U/batchworker/test_repro.py" <<'PY'
import unittest

from worker import Job, run_batch


class Repro(unittest.IsolatedAsyncioTestCase):
    async def test_a_failed_job_is_not_done(self):
        async def model(prompt):
            raise ValueError("model refused")

        async def save(job_id, answer):
            pass

        report = await run_batch([Job("a", "x")], model, save)
        self.assertEqual(report.done, [])
PY
line=$(grep -n 'for task, job in tasks.items():' "$U/batchworker/worker.py" | cut -d: -f1)
[ -n "$line" ] || fail "no breakpoint line"
export line
run <<'CMD'
py python -m unittest test_repro 2>&1 | grep -E '^(Ran|FAIL|OK|AssertionError)'
py python -m pdb -c "b worker.py:$line" -c c -c 'p [(j.id, t.done(), t.exception()) for t, j in tasks.items()]' -m unittest test_repro </dev/null 2>&1 | grep -E '^(Breakpoint|\[)'
CMD

echo '## step 13: fix it; only the characterization lines about the fault may change'
cat > "$WORK/fix2.py" <<'PY'
import pathlib
p = pathlib.Path("worker.py")
old = "    for task, job in tasks.items():\n        report.done.append(job.id)\n"
new = """    for task, job in tasks.items():
        if task.cancelled():
            report.failed[job.id] = "cancelled"
        elif error := task.exception():
            report.failed[job.id] = f"{type(error).__name__}: {error}"
        else:
            report.done.append(job.id)
"""
text = p.read_text()
assert text.count(old) == 1
p.write_text(text.replace(old, new))
PY
cp "$WORK/fix2.py" "$U/batchworker/zz_fix.py"
BOX_RW=1 py python zz_fix.py || fail "the Python fix did not apply"
rm "$U/batchworker/zz_fix.py"
cat > "$U/batchworker/test_cancel.py" <<'PY'
import asyncio
import unittest

from worker import Job, run_batch


class Cancelled(unittest.IsolatedAsyncioTestCase):
    async def test_a_cancelled_job_is_failed(self):
        async def model(prompt):
            if prompt == "stop":
                raise asyncio.CancelledError
            return prompt

        async def save(job_id, answer):
            pass

        jobs = [Job("a", "x"), Job("b", "stop")]
        report = await run_batch(jobs, model, save)
        self.assertEqual(report.done, ["a"])
        self.assertEqual(report.failed, {"b": "cancelled"})
PY
run <<'CMD'
diff -u "$SRC/batchworker/worker.py" batchworker/worker.py | tail -n +3
py python -m unittest test_repro test_cancel test_worker 2>&1 | tail -3
py python -m unittest test_characterize 2>&1 | grep -E '^(AssertionError|First diff|Ran|FAIL)'
sed -i.bak -e 's/\["a", "a", "c"\])  # "c" raised/["a", "a"])/' -e 's/"empty prompt"})/"empty prompt", "c": "ValueError: model refused"})/' batchworker/test_characterize.py
diff batchworker/test_characterize.py.bak batchworker/test_characterize.py
py python -m unittest 2>&1 | tail -3
CMD

echo '## step 14: the exercise checker: programs 3 to 6, as shipped and with the sealed fix'
cd "$SRC" || exit 1
before=0 after=0
for n in 3 4 5 6; do
  rm -rf "$WORK/ex"; cp -R "$SRC" "$WORK/ex"
  ./check.sh "$n" "$WORK/ex" >"$WORK/check.log" 2>&1 || { grep -q 'hidden test still fails' "$WORK/check.log" && before=$((before + 1)); }
  base64 -d < "sealed/program-$n.fix.b64" > "$WORK/fix.patch"
  (cd "$WORK/ex" && git apply "$WORK/fix.patch") || fail "sealed fix $n does not apply"
  ./check.sh "$n" "$WORK/ex" >"$WORK/check.log" 2>&1 && after=$((after + 1))
done
run <<'CMD'
echo "as shipped, the hidden test fails for $before of 4 programs"
echo "with the sealed fix, the checker passes $after of 4"
CMD
[ "$before" = 4 ] && [ "$after" = 4 ] || fail "a sealed test or fix is wrong"
echo 'Deliberate: a change to an existing test is refused before anything runs.'
rm -rf "$WORK/ex"; cp -R "$SRC" "$WORK/ex"
echo '// edited' >> "$WORK/ex/billing/billing_test.go"
run <<'CMD'
./check.sh 5 "$WORK/ex"; echo "exit=$?"
CMD
cd "$U" || exit 1

echo '## step 15: four proposed changes. Every one passes the tests you can see'
cat > "$U/try.sh" <<'SH'
#!/bin/sh
# Usage: try.sh N. Apply patch N to a throw-away copy and run its tests.
mkdir /tmp/p && cp -r go.mod retention patches /tmp/p/ && cd /tmp/p || exit 2
git init -q && git apply "patches/patch-$1.patch" || exit 2
git apply --numstat "patches/patch-$1.patch" | awk '{print "  " $3 ": +" $1 " -" $2}'
go test -race -count=1 ./retention
SH
run <<'CMD'
grep -h -A1 '^Subject' patches/*.patch | grep '^Subject'
for n in 1 2 3 4; do echo "patch $n"; box sh try.sh $n; done
CMD

echo '## step 16: a hidden test decides each patch; only the count is printed'
base64 -d < "$SRC/sealed/patches.b64" | head -4 > "$WORK/verdicts"
"$SRC/check.sh" verdicts "$WORK/verdicts" >"$WORK/verdicts.log" 2>&1 || { grep -c . "$WORK/verdicts.log"; fail "the sealed verdicts do not match the sealed test"; }
run <<'CMD'
tail -1 "$WORK/verdicts.log"
CMD

echo '## step 17: a gate on the diff. Run the gate from the base, never from the change'
rm -rf "$WORK/g"; cp -R "$SRC" "$WORK/g"
g() { git -C "$WORK/g" -c user.name=lab -c user.email=lab@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
g init -q && g add -A && g commit -q -m base || fail "no base commit"
# change NAME SED_EXPRESSION FILE: one edit, written as a diff the gate reads.
change() {
  sed -i.bak "$2" "$WORK/g/$3" && rm "$WORK/g/$3.bak"
  g diff --text --no-renames HEAD > "$U/$1.diff"
  g checkout -q .
}
change weaken '/t.Fatalf("receipt/d' billing/billing_test.go
# A backslash before a real newline is the form both GNU and BSD sed read.
change skip 's/^func TestGivesUp(t \*testing.T) {$/&\
	t.Skip("flaky")/' billing/billing_test.go
change toolbox 's/^go 1.26$/go 1.27/' go.mod
change code 's/100 \* time.Millisecond/200 * time.Millisecond/' billing/billing.go
for f in weaken skip toolbox code; do [ -s "$U/$f.diff" ] || fail "$f.diff is empty"; done
gate() { echo "-- $1.diff, APPROVED_BY='$2'"; box sh -c "go build -o /tmp/gate ./gate && APPROVED_BY='$2' /tmp/gate -approvers asha,bo < $1.diff"; echo "exit=$?"; }
run <<'CMD'
grep '^[-+][^-+]' weaken.diff skip.diff
gate code ''
gate weaken ''
gate skip ''
gate toolbox ''
CMD
echo 'With an approver from the list, and with a name that is not on it.'
run <<'CMD'
gate weaken asha
gate weaken coding-agent
CMD

echo '## step 18: the checker for the seventh program, on a ten-line one'
mkdir -p "$WORK/own/program"
printf 'module seventh\n\ngo 1.26\n' > "$WORK/own/go.mod"
echo '"The newest reading on the dashboard is the oldest one."' > "$WORK/own/SYMPTOM.md"
printf 'package program\n\n// Latest returns the newest of the readings, which arrive oldest first.\nfunc Latest(r []int) int {\n\treturn r[0]\n}\n' > "$WORK/own/program/p.go"
printf 'package program\n\nimport "testing"\n\nfunc TestOne(t *testing.T) {\n\tif Latest([]int{7}) != 7 {\n\t\tt.Fatal("one")\n\t}\n}\n' > "$WORK/own/program/p_test.go"
printf 'package program\n\nimport "testing"\n\nfunc TestSealedTwo(t *testing.T) {\n\tif Latest([]int{1, 2}) != 2 {\n\t\tt.Fatal("two")\n\t}\n}\n' | base64 > "$WORK/own/sealed.b64"
cat > "$WORK/own/wrong.patch" <<'PATCH'
--- a/program/p.go
+++ b/program/p.go
@@ -2,5 +2,8 @@
 
 // Latest returns the newest of the readings, which arrive oldest first.
 func Latest(r []int) int {
+	if len(r) == 0 {
+		return 0
+	}
 	return r[0]
 }
PATCH
cp -R "$WORK/own" "$WORK/weak"
sed 's/TestOne/TestSealedOne/' "$WORK/own/program/p_test.go" | base64 > "$WORK/weak/sealed.b64"
run <<'CMD'
"$SRC/check.sh" own "$WORK/own"; echo "exit=$?"
CMD
echo 'Deliberate: a hidden test that the faulty program already passes proves nothing.'
run <<'CMD'
"$SRC/check.sh" own "$WORK/weak"; echo "exit=$?"
CMD

echo '## footprint: the peaks above are per container, one container at a time'
run <<'CMD'
docker images p20-06-box --format '{{.Repository}} {{.Size}}'
cat /proc/pressure/memory 2>/dev/null || echo "no /proc/pressure on this host"
CMD
echo 'done'
