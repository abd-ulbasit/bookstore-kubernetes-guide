#!/usr/bin/env bash
# Chapter 20.05: make it faster and prove it. Tier A, with no cluster: two
# small services and their load generator run as containers on your machine.
#
# Run it on a machine with Docker whose engine is local; it refuses a remote
# one. It creates containers p20-05-*, an internal network p20-05-net (no route
# out, no published port), a volume p20-05-data and two images, p20-05-faster
# and p20-05-py, and removes all of them on exit. LAB_KEEP=1 keeps the images
# for the rebuild exercise. Nothing reaches a cloud. It needs docker, jq and
# about 4 GB of disk. Images are pinned by digest; Go modules are verified
# against go.sum. The Python service uses the standard library only.
#
# The perf and bpftrace steps observe a process from the host, so they need a
# Linux host and root (sudo). They use the distribution's perf and bpftrace
# packages. Where one is missing the step says so and is skipped; on a GitHub
# Actions runner the script installs what is missing. They only read.
#
# What it shows:
#   1  the programs, built and tested in an image
#   2  one server, a closed-loop and an open-loop client, two different p99s
#   3  two benchmarks that measure nothing
#   4-7   allocations: find, change one thing, prove it, and the GC settings
#   8-11  a lock held across fsync: profiles, a trace, two fixes
#   12-14 the host: first look, a perf CPU profile, fsync timed with bpftrace
#   15-17 a Python handler that blocks its event loop
#   18 the regression check, 19 the exercise, 20 footprint
#
# Steps labelled deliberate fail or misbehave on purpose. Nothing is insecure on
# purpose. Timings come from one machine that other people's machines share:
# compare the runs of one recording with each other, and expect other figures.
#
# LAB_ONLY="8 11" runs the set-up and only those steps (for rehearsals).
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

IMG=p20-05-faster PYIMG=p20-05-py NET=p20-05-net VOL=p20-05-data

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
SRC="$REPO/full-guide/examples/services/faster"
[ -f "$SRC/ledger.go" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v jq >/dev/null 2>&1 || { echo "jq is not installed" >&2; exit 2; }
for o in p20-05-srv p20-05-py "$NET" "$VOL"; do
  docker inspect "$o" >/dev/null 2>&1 && { echo "refusing to run: $o already exists; remove it first" >&2; exit 2; }
done

work=$(mktemp -d) || exit 1
cleanup() {
  docker rm -f p20-05-srv p20-05-py >/dev/null 2>&1
  docker volume rm "$VOL" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  if [ "${LAB_KEEP:-0}" = 1 ]; then
    echo "kept the images; remove with: docker rmi $IMG $PYIMG"
  else
    docker rmi "$IMG" "$PYIMG" >/dev/null 2>&1
  fi
  sudo -n rm -f "$work/perf.data" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# Every container: a numeric non-root user, no capabilities, no new privileges,
# a read-only root file system.
HARD=(--user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp)

# serve FLAGS...: (re)start the Go service with these flags and wait for it.
# SRV_ENV holds extra docker options, such as -e GOGC=400. The journal is on a
# volume, not a tmpfs: fsync on memory costs nothing and would hide the problem.
serve() {
  peak p20-05-srv
  docker rm -f p20-05-srv >/dev/null 2>&1
  # shellcheck disable=SC2086
  docker run -d --name p20-05-srv --network "$NET" --network-alias srv "${HARD[@]}" \
    --cpus 2 --memory 512m -v "$VOL":/data ${SRV_ENV:-} "$IMG" server "$@" >/dev/null || fail "server did not start"
  local i
  for i in $(seq 1 60); do
    docker exec p20-05-srv curl -sf -o /dev/null http://127.0.0.1:8080/debug/runtime && return 0
    sleep 0.5
  done
  docker logs p20-05-srv 2>&1 | tail; fail "server not ready"
}
# load FLAGS...: the load generator, in its own container and CPU allowance.
load() { docker run --rm --network "$NET" "${HARD[@]}" --cpus 1.5 --memory 512m "$IMG" load "$@"; }
# warm URL [METHOD]: two seconds of traffic that no figure is taken from.
warm() { load -url "$1" -method "${2:-GET}" -rate 100 -d 2s >/dev/null; }
# inside CMD...: a container in the server's network namespace, the only place
# its profiling listener on 127.0.0.1 can be reached from.
inside() { docker run --rm --network container:p20-05-srv "${HARD[@]}" -v "$VOL":/data:ro "$IMG" "$@"; }
# offline SCRIPT: a shell in the image with no network.
offline() { docker run --rm --network none "${HARD[@]}" --cpus 2 "$IMG" sh -c "$1"; }
stats() { docker exec p20-05-srv curl -sf http://127.0.0.1:8080/debug/runtime; }
# gc_report BEFORE AFTER: what the collector cost between two readings.
gc_report() {
  jq -rn --argjson a "$1" --argjson b "$2" '($b.gc_cpu_s-$a.gc_cpu_s) as $gc | ($b.user_cpu_s-$a.user_cpu_s) as $u
    | "gc_cycles=\($b.gc_cycles-$a.gc_cycles) gc_cpu=\($gc*100|round/100)s go_code_cpu=\($u*100|round/100)s gc_share=\($gc*100/($gc+$u)|round)% allocated=\(($b.alloc_bytes-$a.alloc_bytes)/1073741824*10|round/10)GiB runtime_memory=\($b.memory_mib|round)MiB"'
}
# The highest memory use any container of one name has had.
peak() {
  local p
  p=$(docker exec "$1" cat /sys/fs/cgroup/memory.peak 2>/dev/null) || return 0
  [ "$p" -gt "$(cat "$work/peak-$1" 2>/dev/null || echo 0)" ] && echo "$p" >"$work/peak-$1"
  return 0
}
hostpid() { docker inspect -f '{{.State.Pid}}' p20-05-srv; }
# have TOOL PACKAGE: true when the host can run TOOL as root.
have() {
  if [ "$(uname -s)" != Linux ] || ! sudo -n true 2>/dev/null; then
    echo "skipped: this step needs a Linux host and sudo without a prompt"; return 1
  fi
  if ! "$1" --version >/dev/null 2>&1 && [ "${GITHUB_ACTIONS:-}" = true ]; then
    sudo apt-get update -qq >/dev/null && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$2" >/dev/null
  fi
  "$1" --version >/dev/null 2>&1 || { echo "skipped: $1 is not installed (package $2)"; return 1; }
}

SUMMARY='http://srv:8080/summary?customer=7'
RESERVE='http://srv:8080/reserve?title={n}'
# Request rates, chosen to be well inside what the faster variant can serve.
SUMMARY_RATE=300

# A fast local disk can finish fsync in well under a millisecond, and the same
# disk can take several a minute later. Deliberate: every commit waits 2 ms
# more, as on a network volume or with a synchronous replica, so that one lock
# held across the commit can serve fewer than 500 requests a second on any
# machine. Every variant is then offered the same 800.
COMMIT=(-commit-delay 2ms) RESERVE_RATE=800

step1() {
  echo '## step 1: the programs are formatted, vetted, race tested and built in an image'
  run <<'CMD'
docker build -q -t p20-05-faster "$SRC" >/dev/null && echo "built p20-05-faster"
docker build -q -t p20-05-py "$SRC/py" >/dev/null && echo "built p20-05-py"
offline 'go version; faster.test -test.v -test.run "Unchanged|Oversells|Stall|DueTime|FailedSync|ASync" 2>&1 | grep -E "^(=== RUN|--- |PASS|FAIL|ok)" | grep -v "=== RUN"'
CMD
  docker image inspect "$IMG" "$PYIMG" >/dev/null 2>&1 || fail "the images did not build"
}

step2() {
  echo '## step 2: one server, two clients. Deliberate: the server stops for 500 ms every 3 s'
  serve -summary structs -stall-every 3s -stall-for 500ms
  warm "$SUMMARY"
  run <<'CMD'
for i in 1 2 3; do
  load -url "$SUMMARY" -c 8 -d 10s
  load -url "$SUMMARY" -rate 400 -d 10s
done
CMD
}

step3() {
  echo '## step 3: two benchmarks that measure nothing, each beside its repair'
  run <<'CMD'
offline 'faster.test -test.run "^$" -test.bench "Bucket" -test.benchtime 300ms 2>&1 | grep ^Benchmark'
offline 'faster.test -test.run "^$" -test.bench "Handler" -test.benchtime 300ms 2>&1 | grep ^Benchmark'
CMD
}

step4() {
  echo '## step 4: the summary endpoint under load: allocations and the collector'
  serve -summary maps
  warm "$SUMMARY"
  local a b
  a=$(stats)
  run <<'CMD'
load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
CMD
  b=$(stats)
  run <<'CMD'
gc_report "$a" "$b"
inside pprof -sample_index=alloc_space -top -nodecount=10 /out/server http://127.0.0.1:6060/debug/pprof/allocs 2>/dev/null | grep -A14 "^Showing"
CMD
  echo '## step 4b: what the compiler moved to the heap in the two builders (go build -gcflags=-m, run in the image build)'
  run <<'CMD'
offline 'grep -E "summary_maps.go.*(escapes|moved)" /out/escapes.txt | head -8'
offline 'echo "heap lines: maps=$(grep -cE "summary_maps.go.*(escapes|moved)" /out/escapes.txt) structs=$(grep -cE "summary_structs.go.*(escapes|moved)" /out/escapes.txt)"'
CMD
}

# bench A B: ten interleaved runs of each implementation, then benchstat.
BENCH='for i in 1 2 3 4 5 6 7 8 9 10; do
  faster.test -test.run "^$" -test.bench "Summary$" -impl=$1 >>/tmp/a.txt
  faster.test -test.run "^$" -test.bench "Summary$" -impl=$2 >>/tmp/b.txt
done
for f in a b; do grep ^Benchmark /tmp/$f.txt | awk -v f=$f "{print \$3}" | sort -n |
  awk -v f=$f "NR==1{lo=\$1} {hi=\$1} END {print \"file \" f \": ns/op from \" lo \" to \" hi \" over \" NR \" runs\"}"; done
benchstat $3=/tmp/a.txt $4=/tmp/b.txt'
bench() { docker run --rm --network none "${HARD[@]}" --cpus 2 "$IMG" sh -c "$BENCH" bench "$@"; }

step5() {
  echo '## step 5: first the noise: the same code against itself, 10 interleaved runs each'
  run <<'CMD'
bench structs structs first again
CMD
  echo '## step 5b: then two changes, one at a time: typed values, then sized slices. 10 interleaved runs each'
  run <<'CMD'
bench maps append maps append
bench append structs append sized
CMD
}

step6() {
  echo '## step 6: the same change under load, three interleaved runs of each'
  local i impl a b
  for i in 1 2 3; do
    for impl in maps structs; do
      serve -summary "$impl"
      warm "$SUMMARY"
      a=$(stats)
      echo "run $i, -summary $impl"
      run <<'CMD'
load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
CMD
      b=$(stats)
      run <<'CMD'
gc_report "$a" "$b"
CMD
    done
  done
}

step7() {
  echo '## step 7: GOGC and GOMEMLIMIT on the old code: memory against collector CPU'
  local setting a b opts
  for setting in GOGC=50 GOGC=100 GOGC=400 'GOGC=off GOMEMLIMIT=400MiB' 'GOGC=off GOMEMLIMIT=64MiB' 'GOGC=off GOMEMLIMIT=40MiB'; do
    opts=""
    for o in $setting; do opts="$opts -e $o"; done
    SRV_ENV=$opts serve -summary maps
    warm "$SUMMARY"
    a=$(stats)
    echo "# server started with $setting"
    load -url "$SUMMARY" -rate $SUMMARY_RATE -d 10s
    b=$(stats)
    gc_report "$a" "$b"
    echo
  done
}

step8() {
  echo '## step 8: the reservation endpoint: slow, although the CPU is not busy. Deliberate: commits wait 2 ms more'
  serve -ledger global "${COMMIT[@]}"
  warm "$RESERVE" POST
  load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 14s >"$work/load8" &
  sleep 3
  run <<'CMD'
docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}' p20-05-srv
inside pprof -top -nodecount=8 /out/server 'http://127.0.0.1:6060/debug/pprof/profile?seconds=8' 2>/dev/null | grep -E -A10 "^Duration|^Showing"
CMD
  wait
  echo "$ load -url \"\$RESERVE\" -method POST -rate $RESERVE_RATE -d 14s"
  cat "$work/load8"; echo
}

# Where goroutines waited: profiles that were off in chapter 06.03.
contention() {
  inside pprof -top -nodecount=6 /out/server "http://127.0.0.1:6060/debug/pprof/$1" 2>/dev/null | grep -A10 "^Showing"
}

step9() {
  echo '## step 9: the mutex profile and the block profile of the same server'
  serve -ledger global "${COMMIT[@]}"
  warm "$RESERVE" POST
  run <<'CMD'
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
contention mutex
contention block
CMD
}

step10() {
  echo '## step 10: the flight recorder keeps the trace of one slow request'
  serve -ledger global "${COMMIT[@]}" -flight 50ms
  run <<'CMD'
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
docker logs p20-05-srv 2>&1 | grep -E "trace written|flight"
CMD
  run <<'CMD'
inside sh -c 'ls -lh /data/flight.trace | awk "{print \$5, \$NF}"; trace -pprof=syscall /data/flight.trace >/tmp/syscall.pprof && pprof -top -nodecount=8 /tmp/syscall.pprof 2>/dev/null | grep -A12 "^Showing"; trace -pprof=sync /data/flight.trace >/tmp/sync.pprof && pprof -top -nodecount=8 /tmp/sync.pprof 2>/dev/null | grep -A12 "^Showing"'
CMD
}

step11() {
  echo '## step 11: hold the lock for less, then split it. Same load, three interleaved rounds'
  local i mode
  for mode in global narrow sharded; do
    serve -ledger "$mode" "${COMMIT[@]}"
    warm "$RESERVE" POST
    echo "# capacity, -ledger $mode"
    run <<'CMD'
load -url "$RESERVE" -method POST -c 64 -d 8s
CMD
  done
  for i in 1 2 3; do
    for mode in global narrow sharded; do
      serve -ledger "$mode" "${COMMIT[@]}"
      warm "$RESERVE" POST
      echo "round $i, -ledger $mode"
      run <<'CMD'
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 10s
CMD
    done
  done
  echo '## step 11b: the mutex profile after holding the lock for less'
  serve -ledger narrow "${COMMIT[@]}"
  warm "$RESERVE" POST
  run <<'CMD'
load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 8s
contention mutex
CMD
}

step12() {
  echo '## step 12: the host first: run queue, memory, pressure'
  [ "$(uname -s)" = Linux ] || { echo "skipped: not a Linux host"; return; }
  serve -ledger global "${COMMIT[@]}"
  load -url "$RESERVE" -method POST -rate $RESERVE_RATE -d 10s >/dev/null &
  sleep 3
  run <<'CMD'
nproc; uptime
vmstat 1 4
free -m
grep . /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory
CMD
  wait
}

step13() {
  echo '## step 13: a CPU profile of the container from the host, with perf'
  have perf "linux-tools-$(uname -r)" || return
  serve -summary maps
  warm "$SUMMARY"
  load -url "$SUMMARY" -rate $SUMMARY_RATE -d 14s >/dev/null &
  sleep 2
  run <<'CMD'
perf --version; cat /proc/sys/kernel/perf_event_paranoid
ls /sys/bus/event_source/devices/ | tr '\n' ' '; echo
sudo perf stat -e cycles,instructions,task-clock -p "$(hostpid)" -- sleep 2 2>&1 | grep -E "cycles|instructions|task-clock"
CMD
  echo '## step 13b: deliberate: without privilege the kernel refuses'
  run <<'CMD'
perf record -e cpu-clock -p "$(hostpid)" -o "$work/refused.data" -- sleep 1 2>&1 | head -8
CMD
  run <<'CMD'
sudo perf record -e cpu-clock -F 99 -g -p "$(hostpid)" -o "$work/perf.data" -- sleep 8 2>&1 | tail -2
sudo perf report -i "$work/perf.data" --no-children -g none --sort sym 2>/dev/null | grep -v "^#" | grep . | head -12
CMD
  echo '## step 13c: the same samples, counted with everything each function called'
  run <<'CMD'
sudo perf report -i "$work/perf.data" --children -g none --sort sym 2>/dev/null | grep -E "faster\.|json\.Marshal$|gcBgMarkWorker$" | head -8
CMD
  wait
}

step14() {
  echo '## step 14: where the time goes while no CPU is used: fsync, timed with bpftrace (no added wait; 64 closed-loop clients)'
  have bpftrace bpftrace || return
  sed -n '3,$p' "$SRC/bpf/fsync.bt"; echo
  local mode
  for mode in global narrow; do
    serve -ledger "$mode"
    warm "$RESERVE" POST
    load -url "$RESERVE" -method POST -c 64 -d 16s >"$work/load14" &
    sleep 1
    echo "# -ledger $mode, 8 seconds of tracing"
    run <<'CMD'
sudo bpftrace --no-warnings "$SRC/bpf/fsync.bt" "$(hostpid)" 8
CMD
    wait
    cat "$work/load14"; echo
  done
}

serve_py() {
  peak p20-05-py
  docker rm -f p20-05-py >/dev/null 2>&1
  docker run -d --name p20-05-py --network "$NET" --network-alias py "${HARD[@]}" \
    --cpus 1 --memory 256m -e SCORER="$1" "$PYIMG" >/dev/null || fail "the scoring service did not start"
  local i
  for i in $(seq 1 60); do
    docker exec p20-05-py python -c 'import urllib.request;urllib.request.urlopen("http://127.0.0.1:8000/healthz")' >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  docker logs p20-05-py 2>&1 | tail; fail "the scoring service is not ready"
}
# Scoring requests and health checks at the same time, both open-loop.
py_load() {
  load -url 'http://py:8000/score?rows=50' -rate 15 -d 10s >"$work/score" &
  load -url 'http://py:8000/healthz' -rate 50 -d 10s >"$work/health"
  wait
  echo "score    $(cat "$work/score")"
  echo "healthz  $(cat "$work/health")"
}
PY_PROFILER=(--pid container:p20-05-py --network none --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp)

step15() {
  echo '## step 15: the scoring service: the health check is slow too'
  serve_py before
  run <<'CMD'
py_load
CMD
}

step16() {
  echo '## step 16: a tracing profiler on one batch, run separately from the service'
  run <<'CMD'
docker run --rm --network none "${HARD[@]}" "$PYIMG" python -m cProfile -s tottime app.py --once 2>/dev/null | grep -B5 -A9 "Ordered by"
CMD
  echo '## step 16b: a sampling profiler attached to the running service. Deliberate first: the same user, no capability'
  serve_py before
  run <<'CMD'
docker run --rm "${PY_PROFILER[@]}" --user 65532:65532 "$PYIMG" python -m profiling.sampling attach -d 2 1 2>&1 | head -8
CMD
  echo '## step 16c: with CAP_SYS_PTRACE, in a container that shares only the process namespace'
  load -url 'http://py:8000/score?rows=50' -rate 15 -d 14s >/dev/null &
  sleep 2
  run <<'CMD'
docker run --rm "${PY_PROFILER[@]}" --user 0:0 --cap-add SYS_PTRACE "$PYIMG" python -m profiling.sampling attach --mode cpu -d 8 1 2>&1 | head -20
CMD
  wait
}

step17() {
  echo '## step 17: compute the reference statistics once: three interleaved runs of each'
  local i s
  for i in 1 2 3; do
    for s in before after; do
      serve_py "$s"
      echo "run $i, SCORER=$s"
      run <<'CMD'
py_load
CMD
    done
  done
}

step18() {
  echo '## step 18: keep the gain: exact limits for counts, a wide limit for time'
  run <<'CMD'
offline 'PERF_TIME=1 faster.test -test.v -test.run "Budget|Limit" -impl=structs'
CMD
  echo '## step 18b: deliberate: the same gate on the old code'
  run <<'CMD'
offline 'PERF_TIME=1 faster.test -test.v -test.run "Budget|Limit" -impl=maps'; echo "exit=$?"
CMD
}

step19() {
  echo '## step 19: rebuild it. The check fails as shipped, then passes with the sealed answer'
  mkdir -p "$work/answer"
  base64 -d <"$SRC/rebuild/answer/export.go.b64" >"$work/answer/export.go" || fail "answer/export.go.b64"
  run <<'CMD'
bash "$SRC/rebuild/check.sh"; echo "exit=$?"
bash "$SRC/rebuild/check.sh" "$work/answer"; echo "exit=$?"
CMD
}

step20() {
  echo '## step 20: footprint'
  serve -ledger global
  serve_py after
  load -url "$SUMMARY" -rate $SUMMARY_RATE -d 8s >/dev/null &
  sleep 4
  run <<'CMD'
docker stats --no-stream --format '{{.Name}} cpu={{.CPUPerc}} mem={{.MemUsage}}'
CMD
  wait
  peak p20-05-srv; peak p20-05-py
  local n
  for n in p20-05-srv p20-05-py; do
    [ -f "$work/peak-$n" ] && echo "$n memory peak over the run: $(($(cat "$work/peak-$n") / 1048576)) MiB"
  done
  run <<'CMD'
docker images --format '{{.Repository}} {{.Size}}' | grep ^p20-05
cat /proc/pressure/memory 2>/dev/null
CMD
}

docker network create --internal "$NET" >/dev/null || fail "no network"
docker volume create "$VOL" >/dev/null || fail "no volume"
step1
for n in ${LAB_ONLY:-$(seq 2 20)}; do "step$n"; done
echo "finished after $SECONDS s"
