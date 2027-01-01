#!/usr/bin/env bash
# Chapter 15.08: feature flags and dark launches. Tier A (kind).
#
# A small book search service (examples/services/flags) has an old and a new
# engine in one binary, reads its flags through the OpenFeature Go SDK, and gets
# them from flagd, which reads one JSON file that a ConfigMap delivers. The
# steps measure what a flag does and how it fails:
#   1 deploy dark, and who may change a flag      6 a fault: switch off or roll back
#   2 one tenant, 5 percent, 25 percent           7 one flag read twice per request
#   3 how long a change takes to arrive           8 flags checked by a build
#   4 the flag service is down                    9 removing a flag
#   5 bad values and a broken file
#
# LAB_ONLY="3 4" runs the set-up and only those steps. Unset runs all nine.
#
# It runs only against a kind cluster (the kubectl context must start with
# kind-), creates the namespace p15-08-flags (restricted), builds two local
# images, loads them into that cluster, and removes all of it on exit. Nothing
# reaches a cloud. Needs docker, kind, kubectl, jq, curl and python3. Go and
# promtool are downloaded at pinned releases and checked against their
# published SHA-256.
set +e

# The two remote-engine guard lines: this script loads images and runs commands
# in the node container, so the Docker engine must be this machine's.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

for tool in docker kind kubectl jq curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool is not installed" >&2; exit 2; }
done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) cluster=${ctx#kind-} ;;
  *) echo "refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC=$REPO/full-guide/examples/services/flags
K8S=$SRC/k8s
[ -f "$SRC/flags.json" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

NS=p15-08-flags
V1=p15-08/flags:v1 V2=p15-08/flags:v2
GO_V=1.26.12 PROM_V=3.17.0
FAILED=0 REV=0

work=$(mktemp -d) && cd "$work" || exit 1
cleanup() {
  kubectl delete ns "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
  docker exec "$cluster-control-plane" crictl rmi "docker.io/$V1" "docker.io/$V2" >/dev/null 2>&1
  docker image rm "$V1" "$V2" >/dev/null 2>&1
  chmod -R u+w "$work" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# run: read a command from stdin, print it as it runs, then run it. expect: fail
# the run unless the last command's output matches.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1 | tee "$work/last"; echo; }
fail() { echo "CHECK FAILED: $*"; FAILED=1; }
die() { echo "CHECK FAILED: $*" >&2; exit 1; }
expect() { grep -Eq -- "$1" "$work/last" || fail "expected: $1"; }

k() { kubectl -n "$NS" "$@"; }
# probe runs the client that is built into the service, from a Pod of its own.
probe() { k exec deploy/driver -- flags probe "$@"; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
secs() { python3 -c "print('%.1f' % (($2 - $1) / 1000))"; }

# --- tools -------------------------------------------------------------------

# fetch URL SHA256 FILE: a file that does not match is removed and never used.
fetch() {
  curl -sSfL --retry 3 -o "$3" "$1" || die "download $1"
  echo "$2  $3" | { sha256sum -c - 2>/dev/null || shasum -a 256 -c -; } >/dev/null 2>&1 ||
    { rm -f "$3"; die "SHA-256 of $1 does not match"; }
}

tools() {
  local os arch go_sha prom_sha
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  case "$(uname -m)" in x86_64) arch=amd64 ;; arm64 | aarch64) arch=arm64 ;; *) die "unknown CPU" ;; esac
  case "$os-$arch" in
    linux-amd64) go_sha=625e6b3f7170876645a980a9c5813c1bba8b3182ba2d06f002b8dcbb599b9f1f
      prom_sha=9a73a05033c76ccec9dba2285eabdd897d347186908fa79417356f915fdb9427 ;;
    linux-arm64) go_sha=f9d17b1a3568a74cf5ff519f43de64dd6b90460fb0fc875324b3df8aba991428
      prom_sha=149efa3659ecb9b656f49ed1c3f6527e5d069730a0f7f54e072afa8f2377ae04 ;;
    darwin-arm64) go_sha=8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d
      prom_sha=9b104a44c145964e774e03a846a81a7021afc2647410a8d486119ca72e8523df ;;
    darwin-amd64) go_sha=2fe7122cfcb50fd1e41e804402900c9ff142bd00aa9e4ffaa0de4f0340b0b5e6
      prom_sha=4828ff9547ed628178fb21aa53f7325669cb131eeca77fda502e38b806578948 ;;
    *) die "no pinned tools for $os-$arch" ;;
  esac
  fetch "https://go.dev/dl/go$GO_V.$os-$arch.tar.gz" "$go_sha" "$work/go.tgz"
  mkdir -p "$work/tools" && tar -xzf "$work/go.tgz" -C "$work/tools" || die "unpack Go"
  fetch "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/prometheus-$PROM_V.$os-$arch.tar.gz" \
    "$prom_sha" "$work/prom.tgz"
  tar -xzf "$work/prom.tgz" -C "$work/tools" "prometheus-$PROM_V.$os-$arch/promtool" || die "unpack promtool"
  export PATH="$work/tools/go/bin:$work/tools/prometheus-$PROM_V.$os-$arch:$PATH"
  export GOTOOLCHAIN=local GOPATH="$work/gopath" GOCACHE="$work/gocache" GOFLAGS=-modcacherw
}

# --- the two images ----------------------------------------------------------

# Version 2 is the release that removes the flag's branch: the new engine,
# always. Step 6 uses it as a release without a flag, step 9 removes the flag.
clean_source() {
  cp -R "$SRC" "$work/v2"
  python3 - "$work/v2/rollout.go" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path).read()
text, a = re.subn(r'\tif f\.client\.Boolean\(ctx, FlagNewEngine.*?\n\treturn Old\n', '\treturn New\n', text, flags=re.S)
text, b = re.subn(r'\tFlagNewEngine     = "search-new-engine"\n', '', text)
assert a == 1 and b == 1, "rollout.go no longer has the shape this edit expects"
open(path, 'w').write(text)
PY
  [ $? = 0 ] || die "could not remove the branch"
  # The tests that drive the old branch go with it.
  rm "$work/v2/rollout_test.go" "$work/v2/server_test.go"
}

images() {
  clean_source
  docker build -q -t "$V1" "$SRC" >"$work/build.log" 2>&1 || { tail -30 "$work/build.log"; die "build v1"; }
  # v2's tests were removed with the branch; the build still vets it.
  sed -i.bak '/TestThisModule/,/^}/d' "$work/v2/cmd/flaglint/lint_test.go" && rm "$work/v2/cmd/flaglint/lint_test.go.bak"
  docker build -q -t "$V2" "$work/v2" >"$work/build2.log" 2>&1 || { tail -30 "$work/build2.log"; die "build v2"; }
  kind load docker-image "$V1" "$V2" --name "$cluster" >/dev/null 2>&1 || die "kind load"
}

# --- manifests ----------------------------------------------------------------

# The manifests are in examples/services/flags/k8s. This makes one Deployment
# and Service of the service from books.yaml.
# app NAME RESOLVER [VAR=VALUE ...]
app() {
  local name=$1 resolver=$2 port=8015 extra="" kv
  shift 2
  [ "$resolver" = rpc ] && port=8013
  for kv in "$@"; do
    extra="$extra- { name: ${kv%%=*}, value: \"${kv#*=}\" }|"
  done
  python3 - "$K8S/books.yaml" "$name" "$resolver" "$port" "$extra" >"$name.yaml" <<'PY'
import sys
path, name, resolver, port, extra = sys.argv[1:]
text = open(path).read()
text = text.replace('name: books,', f'name: {name},').replace('name: books }', f'name: {name} }}')
text = text.replace('"in-process"', f'"{resolver}"').replace('"8015"', f'"{port}"')
print(text.replace('            # more\n', ''.join(f'            {e}\n' for e in extra.split('|') if e)), end='')
PY
  kubectl apply -f "$name.yaml" >/dev/null || die "apply $name"
}
ready() { local d; for d in "$@"; do k rollout status "deploy/$d" --timeout=180s >/dev/null || die "$d did not become ready"; done; }

# --- changing flags ----------------------------------------------------------

# flags_file FILTER OUT: the file in Git, changed by a jq filter, with a new
# revision number so that the lab can tell when it has arrived.
flags_file() {
  REV=$((REV + 1))
  jq --arg rev "$REV" ".metadata.revision = \$rev | $1" "$SRC/flags.json" >"$2" || die "jq $1"
}
apply_file() {
  k create configmap flags --from-file=flags.json="$1" --dry-run=client -o yaml | kubectl apply -f - >/dev/null || die "apply flags"
}
# The kubelet refreshes a mounted ConfigMap on its next sync. Changing an
# annotation on the Pod makes it sync at once.
nudge() { k annotate pod -l app.kubernetes.io/part-of=flag-service "lab/nudge=$(now_ms)" --overwrite >/dev/null 2>&1; }
arrived() {
  local i
  for i in $(seq 1 150); do
    probe ofrep -url http://flagd:8016 -flag search-enabled 2>/dev/null | grep -q "\"revision\":\"$REV\"" && { sleep 1; return; }
    sleep 1
  done
  fail "revision $REV never reached flagd"
}
# set_flags FILTER: apply, nudge and wait. For steps that do not time the delivery.
set_flags() { flags_file "$1" current.json; apply_file current.json; nudge; arrived; }

# The targeting rules the steps use.
new_for_all='.flags["search-new-engine"].targeting = {"if": [true, "on", "off"]}'
target() { printf '.flags["search-new-engine"].targeting = %s' "$1"; }

setup() {
  echo '## set-up: tools, images, namespace, flagd, the service'
  tools
  images
  kubectl apply -f "$K8S/namespace.yaml" >/dev/null && kubectl apply -f "$K8S/network-policies.yaml" >/dev/null ||
    die "namespace and policies"
  flags_file . current.json
  apply_file current.json
  cp "$K8S/flagd.yaml" flagd.yaml
  # The same flagd and ConfigMap, mounted with subPath: step 3 shows that it
  # never updates.
  sed -e 's/name: flagd }/name: flagd-subpath }/' -e 's/name: flagd,/name: flagd-subpath,/' \
    -e 's|mountPath: /etc/flagd, readOnly|mountPath: /etc/flagd/flags.json, subPath: flags.json, readOnly|' \
    flagd.yaml >flagd-subpath.yaml
  kubectl apply -f flagd.yaml >/dev/null && kubectl apply -f flagd-subpath.yaml >/dev/null || die "flagd"
  ready flagd flagd-subpath
  kubectl apply -f "$K8S/driver.yaml" >/dev/null || die "driver"
  app books in-process
  ready driver books
  arrived
  echo 'images built (gofmt, vet and go test -race pass inside the build), flagd and the service are ready'
  echo
}
# base: the state each step starts from.
base() { set_flags .; app books in-process; k scale deploy/books --replicas=1 >/dev/null; ready books; sleep 1; }

# --- the steps ---------------------------------------------------------------

step1() {
  echo '## step 1: the new engine is deployed, switched off'
  base
  run <<'CMD'
cat "$SRC/flags.json"
CMD
  run <<'CMD'
probe count -users 1000
CMD
  expect 'users=1000 old=1000$'
  run <<'CMD'
probe metrics -url http://books:8080 | grep evaluations
CMD
  expect 'flag="search-new-engine",reason="STATIC",variant="off"'

  echo '## step 1b: whoever can change this ConfigMap can change what runs, so say who'
  run <<'CMD'
cat "$K8S/flag-editor-rbac.yaml"
kubectl apply -f "$K8S/flag-editor-rbac.yaml"
CMD
  run <<'CMD'
for who in flag-editor default; do printf '%s may patch configmap/flags: ' "$who"; k auth can-i patch configmap/flags --as="system:serviceaccount:$NS:$who"; done
CMD
  expect 'flag-editor may patch configmap/flags: yes'
  expect 'default may patch configmap/flags: no'
  run <<'CMD'
printf 'flag-editor may patch another ConfigMap: '; k auth can-i patch configmap/other --as="system:serviceaccount:$NS:flag-editor"
CMD
  expect ': no'
}

step2() {
  echo '## step 2a: on for one tenant'
  base
  set_flags "$(target '{"if": [{"==": [{"var": "tenant"}, "acme"]}, "on", "off"]}')"
  run <<'CMD'
jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 1000 -tenant acme
probe count -users 1000 -tenant globex
CMD
  expect 'users=1000 new=1000'
  expect 'users=1000 old=1000'

  echo '## step 2b: on for 5 percent of users, counted over 10,000 user ids'
  set_flags "$(target '{"fractional": [["on", 5], ["off", 95]]}')"
  run <<'CMD'
jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 10000
probe count -users 10000 -list > five.txt; wc -l < five.txt
CMD
  local uin uout
  uin=$(head -1 five.txt)
  uout=$(python3 -c 'import sys; s=set(open("five.txt").read().split()); print(next(u for u in ("user-%05d"%i for i in range(10000)) if u not in s))')
  run <<CMD
probe same -user $uin -n 12
probe same -user $uout -n 12
CMD
  expect "$uin, 12 requests:( new){12}\$"
  expect "$uout, 12 requests:( old){12}\$"

  echo '## step 2c: deliberately broken: the rule buckets by request id instead of user id'
  set_flags "$(target '{"fractional": [{"var": "requestId"}, ["on", 5], ["off", 95]]}')"
  run <<CMD
jq -c '.flags["search-new-engine"].targeting' current.json
probe count -users 10000
probe same -user $uin -n 100
CMD
  expect "$uin, 100 requests:.*old.*new|$uin, 100 requests:.*new.*old"

  echo '## step 2d: back to the user id, and from 5 to 25 percent'
  set_flags "$(target '{"fractional": [["on", 25], ["off", 75]]}')"
  run <<'CMD'
probe count -users 10000 -list > quarter.txt; wc -l < quarter.txt
printf 'in at 5 percent and not at 25: '; comm -23 five.txt quarter.txt | wc -l
CMD
  expect 'not at 25: +0$'

  echo '## step 2e: deliberately broken: the same 25 percent with the variants written in the other order'
  set_flags "$(target '{"fractional": [["off", 75], ["on", 25]]}')"
  run <<'CMD'
probe count -users 10000 -list > swapped.txt; wc -l < swapped.txt
printf 'in at 5 percent and still in: '; comm -12 five.txt swapped.txt | wc -l
CMD
  expect 'still in: +0$'
}

# first_after DEPLOY PATTERN MS: when a matching log line was first written
# after MS, by the kubelet's timestamp.
first_after() {
  k logs "deploy/$1" --timestamps --since=200s 2>/dev/null | python3 -c '
import sys, re, datetime
for line in sys.stdin:
    stamp, _, rest = line.partition(" ")
    if re.search(sys.argv[1], rest):
        head, frac = re.match(r"([^.Z]+)\.?(\d*)Z", stamp).groups()
        t = datetime.datetime.fromisoformat(head + "+00:00").timestamp() + float("0." + (frac or "0"))
        if t * 1000 >= int(sys.argv[2]):
            print(int(t * 1000)); break
' "$2" "$3"
}

# delivery RUNS NUDGE: change the flag, then find where the time went.
delivery() {
  local i want filter t0 t1 t2 t3
  for i in $(seq 1 "$1"); do
    if [ $((DELIVERIES % 2)) = 0 ]; then want=new filter=$new_for_all; else want=old filter=.; fi
    DELIVERIES=$((DELIVERIES + 1))
    # Start at a random point of the kubelet's sync period.
    sleep $((RANDOM % 40))
    flags_file "$filter" current.json
    t0=$(now_ms)
    apply_file current.json
    [ "$2" = yes ] && nudge
    t3=$(probe until -want "$want")
    [ -n "$t3" ] || { fail "run $i: no $want engine"; continue; }
    sleep 1
    t1=$(first_after flagd 'filepath event' "$t0")
    t2=$(first_after books 'PROVIDER_CONFIGURATION_CHANGED' "$t0")
    [ -n "$t1" ] && [ -n "$t2" ] || { fail "run $i: a log line is missing"; continue; }
    echo "run $i: file changed in the flagd Pod after $(secs "$t0" "$t1")s, SDK had the new rules after $(secs "$t0" "$t2")s, first $want answer after $(secs "$t0" "$t3")s"
  done
}

step3() {
  echo '## step 3a: how long a ConfigMap change takes to reach users (times from kubectl apply)'
  base
  DELIVERIES=0
  delivery 5 no
  echo
  echo '## step 3b: the same change, with an annotation on the flagd Pod right after the apply'
  delivery 3 yes
  echo
  echo '## step 3c: deliberately broken: the flag file mounted with subPath'
  sleep 5
  set_flags "$new_for_all"
  run <<'CMD'
echo "Git and the ConfigMap are at revision $REV."
probe ofrep -url http://flagd:8016
probe ofrep -url http://flagd-subpath:8016
CMD
  grep -q "\"revision\":\"1\"" last || fail "the subPath mount should still hold revision 1"
}

same_for() { local s; for s in "$@"; do printf '%-14s ' "$s:"; probe same -url "http://$s:8080" -n 6; done; }

step4() {
  echo '## step 4a: the flag service goes down while the service is running'
  base
  set_flags "$new_for_all"
  app books-rpc rpc
  ready books-rpc
  sleep 2
  run <<'CMD'
same_for books books-rpc
k scale deploy/flagd --replicas=0
sleep 20
same_for books books-rpc
CMD
  expect '^books: +user-00001, 6 requests:( new){6}$'
  expect '^books-rpc: +user-00001, 6 requests:( old){6}$'
  run <<'CMD'
probe metrics -url http://books-rpc:8080 | grep evaluations
k logs deploy/books-rpc | grep 'flags:'
k logs deploy/books | grep 'flags:' | tail -3
CMD

  echo '## step 4b: the program starts while the flag service is down'
  app books-startup in-process STARTUP=wait
  app books-kill in-process KILL_SWITCH_DEFAULT=false
  run <<'CMD'
k rollout restart deploy/books >/dev/null; ready books books-kill
sleep 25
k get pods -l 'app.kubernetes.io/name in (books,books-startup,books-kill)'
CMD
  expect '^books-startup.* 0/1 '
  run <<'CMD'
k logs deploy/books-startup --previous 2>/dev/null | grep -v '^[{[:space:]]' | tail -3
CMD
  expect 'flag provider'
  run <<'CMD'
same_for books books-kill
probe metrics -url http://books:8080 | grep evaluations
CMD
  expect '^books: +user-00001, 6 requests:( old){6}$'
  expect '^books-kill: +user-00001, 6 requests:( off){6}$'

  echo '## step 4c: the flag service comes back; nothing is restarted'
  local t0 t3
  t0=$(now_ms)
  k scale deploy/flagd --replicas=1 >/dev/null
  t3=$(probe until -want new)
  echo "books answered from the new engine again $(secs "$t0" "${t3:-$t0}")s after flagd was scaled up"
  [ -n "$t3" ] || fail "books did not recover"
  ready flagd
  echo

  echo '## step 4d: search is switched off by its kill switch, and then the flag service goes down'
  set_flags "$new_for_all | .flags[\"search-enabled\"].defaultVariant = \"off\""
  # A new books-rpc, so that this is the first outage its connection has seen,
  # as in 4a.
  app books-rpc rpc
  k rollout restart deploy/books-rpc >/dev/null
  ready books-rpc
  sleep 8
  # Both have the new value before the outage starts.
  probe until -url http://books:8080 -want off >/dev/null && probe until -url http://books-rpc:8080 -want off >/dev/null ||
    fail "the kill switch did not reach both services"
  run <<'CMD'
same_for books books-rpc
k scale deploy/flagd --replicas=0
sleep 25
same_for books books-rpc
k get pods -l app.kubernetes.io/name=flagd
sleep 60
same_for books books-rpc
CMD
  expect '^books: +user-00001, 6 requests:( off){6}$'
  run <<'CMD'
k logs deploy/books-rpc | grep 'flags:'
probe metrics -url http://books-rpc:8080 | grep 'evaluations.*search-enabled'
CMD
  k scale deploy/flagd --replicas=1 >/dev/null
  ready flagd
  k delete deploy/books-rpc deploy/books-startup deploy/books-kill svc/books-rpc svc/books-startup svc/books-kill >/dev/null
}

errors_metric() { probe metrics -url http://books:8080 | grep 'search-new-engine.*reason="ERROR"'; }

# revert: put the good file back and time the recovery, without a nudge.
revert() {
  local t0 t3
  flags_file "$new_for_all" current.json
  sleep $((RANDOM % 30))
  t0=$(now_ms)
  apply_file current.json
  t3=$(probe until -want new)
  echo "revert applied; first answer from the new engine after $(secs "$t0" "${t3:-$t0}")s"
  [ -n "$t3" ] || fail "no recovery"
  arrived
  echo
}

step5() {
  echo '## step 5a: a wrong type: the variants are strings, the code asks for a boolean'
  base
  set_flags "$new_for_all"
  # New Pods, so that the counters start at zero.
  k rollout restart deploy/books >/dev/null
  ready books
  sleep 8
  set_flags "$new_for_all | .flags[\"search-new-engine\"].variants = {\"on\": \"yes\", \"off\": \"no\"}"
  run <<'CMD'
probe same
errors_metric
CMD
  expect 'requests:( old){12}$'
  expect 'TYPE_MISMATCH'
  revert

  echo '## step 5b: a variant that does not exist: the rule returns "onn"'
  set_flags "$(target '{"if": [true, "onn", "off"]}')"
  run <<'CMD'
probe same
errors_metric
CMD
  expect 'requests:( old){12}$'
  expect 'GENERAL'
  revert

  echo '## step 5c: a broken file: the last 30 bytes are missing'
  # New Pods, so that the counters of 5a and 5b are gone.
  k rollout restart deploy/books >/dev/null
  ready books
  sleep 8
  flags_file "$new_for_all" good.json
  head -c $(($(wc -c <good.json) - 30)) good.json >broken.json
  apply_file broken.json
  nudge
  local i
  for i in $(seq 1 60); do k logs deploy/flagd | grep -q 'error setting state' && break; sleep 2; done
  run <<'CMD'
k logs deploy/flagd | grep 'error setting state' | tail -1 | cut -c1-200
probe same
probe metrics -url http://books:8080 | grep -c 'reason="ERROR"'
probe metrics -url http://flagd:8014 | grep -o '^feature_flag_flagd_sync[a-z_]*' | sort -u
k get pods -l app.kubernetes.io/name=flagd
CMD
  expect 'requests:( new){12}$'
  expect '^0$'

  echo '## step 5d: the flagd Pod is replaced while the file is still broken'
  run <<'CMD'
k delete pod -l app.kubernetes.io/name=flagd --wait=true
sleep 20
k get pods -l app.kubernetes.io/name=flagd
probe same
CMD
  expect ' 0/1 '
  expect 'requests:( new){12}$'

  echo '## step 5e: deliberately broken: the same, with the readiness probe removed'
  run <<'CMD'
k patch deploy/flagd --type=json -p '[{"op":"remove","path":"/spec/template/spec/containers/0/readinessProbe"}]'
ready flagd; sleep 20
probe same
errors_metric
CMD
  expect 'requests:( old){12}$'
  expect 'FLAG_NOT_FOUND'
  kubectl apply -f flagd.yaml >/dev/null
  revert
  ready flagd

  echo '## step 5f: the alert on reason="ERROR", tested with promtool'
  run <<'CMD'
cat "$SRC/alerts.yaml"
(cd "$SRC" && promtool check rules alerts.yaml && promtool test rules alerts_test.yaml)
CMD
  expect 'SUCCESS'
}

# fixed HOW: with requests failing, do HOW and time the last failure.
fixed() {
  local t0 out err
  probe clean -quiet 8s >clean.txt 2>&1 &
  local pid=$!
  sleep 2
  t0=$(now_ms)
  case $1 in
    flag) apply_file current.json ;;
    flag-nudged) apply_file current.json; nudge ;;
    undo) k rollout undo deploy/books >/dev/null ;;
  esac
  wait $pid
  out=$(grep -o 'last_failure_ms=[0-9]*' clean.txt | cut -d= -f2)
  [ -n "$out" ] || { fail "$1: $(cat clean.txt)"; return; }
  err=$(grep -o 'new_error_ms=[0-9]*' clean.txt | cut -d= -f2)
  echo "$1: last failed request $(secs "$t0" "$out")s, last new-error $(secs "$t0" "$err")s; failed: $(sed 's/.*new_error_ms=[0-9]* //' clean.txt)"
}

step6() {
  echo '## step 6a: the new engine has a fault for some queries; half the users are on it'
  base
  set_flags "$(target '{"fractional": [["on", 50], ["off", 50]]}')"
  app books in-process
  k rollout restart deploy/books >/dev/null
  ready books
  sleep 8
  run <<'CMD'
probe load -for 10s
probe metrics -url http://books:8080 | grep -E '^books_search|search-new-engine'
CMD
  expect 'books_search_total\{engine="new",outcome="error"\}'
  grep -q 'engine="old",outcome="error"' last && fail "the old engine should not fail"

  echo '## step 6b: time from "switch the flag off" to the last failed request, 2 replicas'
  k scale deploy/books --replicas=2 >/dev/null
  ready books
  local i
  for i in 1 2 3 4 5; do
    set_flags "$new_for_all"
    sleep $((RANDOM % 45))
    flags_file . current.json
    printf 'run %s, ' "$i"
    fixed flag
    arrived
  done
  echo
  echo '## step 6c: the same with the annotation after the apply'
  for i in 1 2 3; do
    set_flags "$new_for_all"
    flags_file . current.json
    printf 'run %s, ' "$i"
    fixed flag-nudged
    arrived
  done
  echo
  echo '## step 6d: the same fault released without a flag (image v2), removed with rollout undo'
  set_flags .
  for i in 1 2 3 4 5; do
    k set image deploy/books app="$V2" >/dev/null
    ready books
    sleep 8
    printf 'run %s, ' "$i"
    fixed undo
    ready books
  done
  echo
  k scale deploy/books --replicas=1 >/dev/null
}

step7() {
  echo '## step 7: the flag changes while requests are in flight (200 ms between the two stages)'
  base
  app books-once in-process WORK=200ms
  app books-twice in-process WORK=200ms READ_FLAG_TWICE=true
  ready books-once books-twice
  probe load -url http://books-once:8080 -for 45s >once.txt 2>&1 &
  local a=$!
  probe load -url http://books-twice:8080 -for 45s >twice.txt 2>&1 &
  local b=$! i
  sleep 3
  for i in 1 2 3; do
    set_flags "$new_for_all"
    sleep 3
    set_flags .
    sleep 3
  done
  wait $a $b
  run <<'CMD'
echo "read once:  $(cat once.txt)"
echo "read twice: $(cat twice.txt)"
CMD
  grep -q 'mixed=' once.txt && fail "one read per request must never mix"
  grep -q 'mixed=' twice.txt || fail "reading twice should have mixed engines"
  k delete deploy/books-once deploy/books-twice svc/books-once svc/books-twice >/dev/null
}

# lint DIR FILE [ARGS]: the check a build runs.
lint() {
  local dir=$1 file=$2
  shift 2
  (cd "$SRC" && go run ./cmd/flaglint -flags "$file" "$@" "$dir"; echo "exit=$?") 2>&1 | grep -v '^go: downloading'
}

step8() {
  echo '## step 8: the check a build runs on the flag file and the code'
  run <<'CMD'
lint . flags.json
CMD
  expect 'flaglint: ok'
  run <<'CMD'
lint . flags.json -today 2027-06-01
CMD
  expect 'search-new-engine: remove_by 2027-03-31 has passed'
  jq 'del(.flags["search-new-engine"].metadata.owner, .flags["search-new-engine"].metadata.purpose)' "$SRC/flags.json" >no-owner.json
  jq 'del(.flags["search-enabled"])' "$SRC/flags.json" >missing.json
  jq '.flags["old-banner"] = .flags["search-enabled"]' "$SRC/flags.json" >unused.json
  jq '.flags["search-new-engine"].variants = {"on": "yes", "off": "no"}' "$SRC/flags.json" >wrong-type.json
  local f
  for f in no-owner missing unused wrong-type; do
    run <<CMD
lint . "\$work/$f.json"
CMD
    expect 'exit=1'
  done
}

step9() {
  echo '## step 9a: deliberately in the wrong order: the flag is deleted while the code still reads it'
  base
  set_flags "$new_for_all"
  run <<'CMD'
probe count -users 1000
CMD
  expect 'new=1000'
  set_flags 'del(.flags["search-new-engine"])'
  run <<'CMD'
probe count -users 1000
errors_metric
CMD
  expect 'old=1000'
  expect 'FLAG_NOT_FOUND'

  echo '## step 9b: the right order. First the branch is deleted from the code'
  set_flags "$new_for_all"
  run <<'CMD'
diff -u "$SRC/rollout.go" "$work/v2/rollout.go" | tail -n +3
CMD
  run <<'CMD'
lint "$work/v2" flags.json
CMD
  expect 'search-new-engine: no code reads it'
  jq '.flags["search-new-engine"].metadata.retiring = true' "$SRC/flags.json" >retiring.json
  run <<'CMD'
lint "$work/v2" "$work/retiring.json"
CMD
  expect 'flaglint: ok'
  echo '## step 9c: then the release, and only when no old Pod is left, the flag'
  run <<'CMD'
k set image deploy/books app="$V2" && ready books
probe count -users 1000
CMD
  expect 'new=1000'
  set_flags 'del(.flags["search-new-engine"])'
  run <<'CMD'
probe count -users 1000
probe metrics -url http://books:8080 | grep evaluations
CMD
  expect 'new=1000'
  grep -q 'search-new-engine' last && fail "version 2 must not evaluate the removed flag"
  jq 'del(.flags["search-new-engine"])' "$SRC/flags.json" >removed.json
  run <<'CMD'
lint "$work/v2" "$work/removed.json"
CMD
  expect 'flaglint: ok'
}

footprint() {
  local restarts
  restarts=$(k get pods -l app.kubernetes.io/name=driver -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}')
  [ "$restarts" = 0 ] || { fail "the driver restarted $restarts times"; k logs deploy/driver --previous | head -20; }
  sleep 15
  echo '## footprint: the node container and its memory pressure, with the lab deployed'
  run <<'CMD'
k get pods --no-headers
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$cluster-control-plane"
docker exec "$cluster-control-plane" cat /proc/pressure/memory
CMD
}

setup
for s in ${LAB_ONLY:-1 2 3 4 5 6 7 8 9}; do "step$s"; done
footprint
echo "lab finished, checks failed: $FAILED"
exit "$FAILED"
