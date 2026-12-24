#!/usr/bin/env bash
# Appendix G: the troubleshooting gauntlet. Tier A (kind).
#
#   g-gauntlet.sh setup core|gpu|data|delivery|training|app [N ...]
#   g-gauntlet.sh list [all]
#   g-gauntlet.sh inject N
#   g-gauntlet.sh check [N]
#   g-gauntlet.sh reset
#   g-gauntlet.sh blind
#   g-gauntlet.sh shift start|note|close|check|end|review   (app pack only)
#   g-gauntlet.sh teardown
#   g-gauntlet.sh help
#
# What it does. It builds a kind cluster of its own, pg-gauntlet (one control
# plane and one worker, kubeconfig context kind-pg-gauntlet), installs one pack
# of scenarios, and then breaks the cluster on request, one fault at a time. You
# find the fault with the tools of the guide. "check" tells you whether it is
# fixed; "reset" puts the cluster back to a known-good state and verifies that.
# "blind" picks a scenario for you and shows only its symptom and a time box.
# Print nothing about a fault, a fix or a chapter before you ask: "help",
# "list", "inject" and "blind" show symptoms and titles only. "blind" hides the
# scenario's number from the harness's own output, but not from the cluster: the
# namespace name (g-sNN) and the label gauntlet.example/scenario carry it, as they
# are part of what a person on call sees. Blind play is on your honour: do not
# look up the number. While a blind scenario is injected, "inject" and "check"
# refuse a number, so they cannot be used to find out which one it is.
# "check" never changes the fault or its fix, but it can act on the cluster to
# test it: checks 9, 23, 29, 30 and 31 send load, and check 23 restarts the web
# Deployment (it asks the Pods to roll, to see whether requests are dropped).
# In the app pack the symptom is an alert, read from the pack's Alertmanager.
# Its service is under load all the time; a check there watches it for about a
# minute and then tests the cause, for some seconds with a slower or failing
# dependency.
#
# What it creates. Only the cluster pg-gauntlet and a state directory (G_HOME,
# by default under your home directory, because VM-based Docker engines share
# only the home directory into the VM). The cluster's namespaces are g-base and
# g-sNN (or g-sNN-WORD) for scenario NN, each at Pod Security restricted, each
# with a ServiceAccount "app" that mounts no token and a default-deny
# NetworkPolicy with an allow for DNS and one for the namespace itself. The app
# pack uses g-app and g-mon for all of its scenarios. A
# scenario that needs open traffic or a privileged namespace says so in its
# file. Workloads carry the baseline of the guide (docs/security-first-authoring
# section 1) unless the scenario's fault is that very setting. Every object
# carries the label gauntlet.example/scenario. A kind node is a container on the
# machine that runs kind, so every node-side change is a docker exec into the
# node container. Nothing here reaches a cloud account, and nothing touches the
# host beyond those docker exec calls, the kind cluster and G_HOME.
#
# The cluster. Pod Security is the default of examples/security-lab/kind/
# (cluster-restricted-default.yaml). etcd runs with unsafe-no-fsync: the lab
# cluster is disposable and a runner's disk is slow, so the fsync is skipped.
# Never set it on a cluster whose data you need. The core pack's etcd also has
# a 32 MiB quota. kind v0.33.0 and kubectl v1.37.2 are downloaded here and
# checked against the SHA-256 their projects publish, before they are used.
# Third-party images are pinned by digest. It refuses to run against a remote
# Docker engine, and every command checks that the only kubectl context is
# kind-pg-gauntlet.
#
# Exit codes: 0 success; 1 not fixed, or known-good failed; 2 refused (usage or
# environment); 3 inject failed.
set +e

here=$(cd "$(dirname "$0")" && pwd)
. "$here/g-gauntlet/lib.sh"
. "$here/g-gauntlet/shift.sh"

usage() {
  cat <<'TXT'
usage: g-gauntlet.sh COMMAND

  setup PACK [N ...]  build the cluster for one pack (core, gpu, data, delivery,
                      training or app) and prepare the listed scenarios
                      (default: all of the pack)
  list [all]          the prepared scenarios: number, time box, title
  inject N            break the cluster as scenario N and show the symptom
  check [N]           test whether the injected scenario is fixed (it never changes
                      the fault or its fix; checks 9, 23, 29, 30 and 31 send load,
                      and 23 restarts the web Deployment; in the app pack every
                      check takes over a minute and disturbs the service briefly)
  reset               return to the known-good state, and verify it
  blind               inject a random prepared scenario; show only its symptom
  shift COMMAND       app pack: a shift with hidden faults and a pager
                      (start, note, close, check, end, review; "shift help")
  teardown            delete the cluster and everything the harness made
  help                this text

State lives in $G_HOME (default ~/.local/state/g-gauntlet). Set G_SEED to make
blind repeatable and G_VARIANT to pin a scenario's variant.
TXT
}

[ "${1:-help}" = help ] || [ "${1:-}" = -h ] || [ "${1:-}" = --help ] && { usage; exit 0; }

# Reading a report needs no cluster and no Docker.
if [ "${1:-}" = shift ] && [ "${2:-}" = review ]; then shift 2; shift_review "$@"; exit $?; fi

# Refuse a remote Docker engine before the first docker call.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

g_home_ok || exit 2
. "$here/g-gauntlet/base.sh"
PSA_SRC="$here/../kind/pod-security-admission.yaml"

# Load the scenario files. A scenario file defines functions and registers its
# scenarios with g_register; nothing runs at source time. With G_SMOKE=1 only
# smoke.sh is loaded (the framework's own test, which reuses the numbers 2 and
# 13 of the core pack); otherwise every file but lib.sh, base.sh and smoke.sh.
g_load_scenarios() {
  local f base fn nn
  G_REGISTRY=; G_REG_ERR=
  for f in "$here"/g-gauntlet/*.sh; do
    base=$(basename "$f")
    case "$base" in lib.sh|base.sh|shift.sh) continue ;; esac
    if [ "${G_SMOKE:-}" = 1 ]; then [ "$base" = smoke.sh ] || continue; else [ "$base" != smoke.sh ] || continue; fi
    G_CUR_FILE=$base
    . "$f"
  done
  G_CUR_FILE=
  for nn in $(printf '%s' "$G_REGISTRY" | cut -d'|' -f1); do
    if ! g_pack_valid "$(g_reg_get "$nn" 2)"; then G_REG_ERR="$G_REG_ERR
scenario $nn ($(g_reg_get "$nn" 6)): unknown pack '$(g_reg_get "$nn" 2)'"; fi
    for fn in prep inject symptom check reset; do
      type "s${nn}_$fn" >/dev/null 2>&1 || G_REG_ERR="$G_REG_ERR
scenario $nn ($(g_reg_get "$nn" 6)): the function s${nn}_$fn is not defined"
    done
  done
  if [ -n "$G_REG_ERR" ]; then
    echo "g-gauntlet: refusing to start: the scenario files are not valid:$G_REG_ERR" >&2
    return 1
  fi
}

refuse() { echo "g-gauntlet: $*" >&2; exit 2; }

# need_cluster: the common preamble of every command that touches the cluster.
need_cluster() {
  g_ctx_check || exit 2
  G_PACK=$(g_state_get pack)
  [ -n "$G_PACK" ] || refuse "no pack is set up; run setup first"
}

# in_prepped N: is scenario N prepared in this cluster?
in_prepped() { grep -qx "$1" "$G_HOME/prepped" 2>/dev/null; }

# --- setup -----------------------------------------------------------------------

cmd_setup() {
  local pack=$1 n nn nums="" t
  [ -n "$pack" ] || { usage >&2; exit 2; }
  g_pack_valid "$pack" || refuse "unknown pack '$pack' (core, gpu, data, delivery, training or app)"
  shift
  # Every host tool a pack or a fix needs is checked here, before the cluster is built.
  for t in docker curl tar awk sed grep python3 openssl; do command -v "$t" >/dev/null 2>&1 || refuse "$t is not installed"; done
  case "$pack" in core|gpu|training) command -v jq >/dev/null 2>&1 || refuse "jq is not installed (the $pack pack and its fixes use it)" ;; esac
  command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 || refuse "neither sha256sum nor shasum is installed"
  docker info >/dev/null 2>&1 || refuse "docker is not reachable"
  [ -f "$PSA_SRC" ] || refuse "not in the repository: $PSA_SRC is missing"
  # The default is every scenario of the pack, so blind play gives nothing away.
  if [ $# -eq 0 ]; then nums=$(g_reg_pack_numbers "$pack"); else
    for n in "$@"; do
      nn=$(g_pad "$n") || refuse "'$n' is not a scenario number"
      g_reg_has "$nn" || refuse "scenario $((10#$nn)) is not registered"
      [ "$(g_reg_get "$nn" 2)" = "$pack" ] || refuse "scenario $((10#$nn)) belongs to the pack $(g_reg_get "$nn" 2), not $pack"
      nums="$nums $nn"
    done
  fi
  # One cluster at a time, named pg-gauntlet. Never touch one that is there.
  if docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | grep -q .; then
    if [ -f "$G_HOME/made-cluster" ]; then refuse "a kind cluster named $G_CLUSTER exists, made from this state directory; run teardown first"; fi
    refuse "a kind cluster named $G_CLUSTER exists and this state directory did not make it; nothing was touched. Remove it yourself if it is not needed: kind delete cluster --name $G_CLUSTER"
  fi
  [ -z "$(g_state_get pack)" ] || refuse "this state directory still holds a $(g_state_get pack) pack; run teardown first"

  g_env
  g_tools_ensure || { echo "g-gauntlet: the tools did not pass their checksum check; nothing was used" >&2; exit 2; }
  mkdir -p "$G_HOME/policies" "$G_HOME/work" "$G_HOME/saved"
  cp "$PSA_SRC" "$G_HOME/policies/pod-security-admission.yaml"
  g_kind_config "$pack" > "$G_HOME/work/kind.yaml"

  setup_fail() { echo "g-gauntlet: setup failed: $1; deleting what it made" >&2; cmd_teardown >/dev/null 2>&1; exit 2; }
  echo "g-gauntlet: creating the kind cluster $G_CLUSTER (one control plane, one worker) for the $pack pack"
  # Tear down on an interrupt too: the cluster must not outlive a failed setup.
  trap 'setup_fail "interrupted"' INT TERM
  g_state_set made-cluster yes   # from here on, teardown may remove a cluster of this name
  kind create cluster --config "$G_HOME/work/kind.yaml" --kubeconfig "$G_HOME/kubeconfig" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context|ERROR'
  [ "${PIPESTATUS[0]}" = 0 ] && [ -f "$G_HOME/kubeconfig" ] || setup_fail "kind could not create the cluster"
  g_ctx_check || setup_fail "the kubectl context is not $G_CTX"
  g_state_set pack "$pack"
  echo "g-gauntlet: base set-up for the $pack pack"
  "base_$pack" || setup_fail "the base set-up of the $pack pack"
  : > "$G_HOME/prepped"
  for nn in $nums; do
    echo "g-gauntlet: preparing scenario $((10#$nn))"
    G_PHASE=prep G_SCEN=$nn "s${nn}_prep" >"$G_HOME/work/prep-$nn.log" 2>&1 || { tail -n 20 "$G_HOME/work/prep-$nn.log" >&2; setup_fail "the prep of scenario $((10#$nn))"; }
    G_PHASE= G_SCEN=
    echo "$nn" >> "$G_HOME/prepped"
  done
  g_known_good || setup_fail "the cluster is not known-good after set-up"
  trap - INT TERM
  echo
  echo "g-gauntlet: ready. In the shell where you work, run:"
  echo "  export KUBECONFIG=$G_HOME/kubeconfig"
  echo "  export PATH=$G_HOME/bin:\$PATH"
}

# --- list --------------------------------------------------------------------------

cmd_list() {
  local nn pack nums
  if [ "${1:-}" = all ]; then
    printf '%s' "$G_REGISTRY" | sort | awk -F'|' '{printf "%s  %-9s %3d min  %s\n", $1, $2, $4, $5}'
    return 0
  fi
  [ -f "$G_HOME/prepped" ] || refuse "no pack is set up; run setup first"
  for nn in $(sort "$G_HOME/prepped"); do
    printf '%s  %3d min  %s\n' "$nn" "$(g_reg_get "$nn" 4)" "$(g_reg_get "$nn" 5)"
  done
}

# --- inject, blind -----------------------------------------------------------------

# do_inject NN BLIND: mark the scenario injected, run its inject (output kept
# in a log, because it must not print the fault), then show the symptom.
do_inject() {
  local nn=$1 blind=$2 log="$G_HOME/work/inject-$1.log"
  g_state_set injected "$nn"; g_state_set injected_at "$(date +%s)"; g_state_set blind "$blind"
  G_PHASE=inject G_SCEN=$nn
  "s${nn}_inject" >"$log" 2>&1
  local rc=$?
  G_PHASE= G_SCEN=
  if [ "$rc" -ne 0 ]; then
    echo "g-gauntlet: inject failed (the log follows, then a reset)" >&2
    tail -n 30 "$log" >&2
    cmd_reset >&2
    return 3
  fi
  G_PHASE=symptom G_SCEN=$nn
  "s${nn}_symptom" 2>&1
  G_PHASE= G_SCEN=
  echo "time box: $(g_reg_get "$nn" 4) minutes"
}

cmd_inject() {
  local nn
  nn=$(g_pad "${1:-}") || { usage >&2; exit 2; }
  need_cluster
  shift_guard
  if [ -n "$(g_state_get injected)" ]; then
    if [ "$(g_state_get blind)" = yes ]; then refuse "a scenario is already injected; run reset first"; fi
    refuse "scenario $((10#$(g_state_get injected))) is already injected; run reset first"
  fi
  g_reg_has "$nn" || refuse "scenario $((10#$nn)) is not registered"
  [ "$(g_reg_get "$nn" 2)" = "$G_PACK" ] || refuse "scenario $((10#$nn)) is not in the $G_PACK pack"
  in_prepped "$nn" || refuse "scenario $((10#$nn)) was not prepared; run setup with it"
  echo "g-gauntlet: injecting scenario $((10#$nn))"
  do_inject "$nn" no
  return $?
}

cmd_blind() {
  local nums count pick idx
  need_cluster
  shift_guard
  [ -z "$(g_state_get injected)" ] || refuse "a scenario is already injected; run reset first"
  nums=$(sort "$G_HOME/prepped")
  count=$(printf '%s\n' "$nums" | grep -c .)
  [ "$count" -ge 1 ] || refuse "no scenario is prepared"
  [ -n "${G_SEED:-}" ] && RANDOM=$G_SEED
  # Take the random number here, not in a command substitution: bash 5 reseeds
  # RANDOM in a subshell, which would make G_SEED useless.
  idx=$((RANDOM % count + 1))
  pick=$(printf '%s\n' "$nums" | sed -n "${idx}p")
  echo "g-gauntlet: a scenario has been injected, and you are not told which"
  do_inject "$pick" yes
  local rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  echo
  echo "when you think it is fixed: g-gauntlet.sh check"
  echo "to give up and put the cluster back: g-gauntlet.sh reset"
}

# --- check -------------------------------------------------------------------------

cmd_check() {
  local nn out rc blind total bad
  need_cluster
  shift_guard
  # While a blind scenario is injected, a number would say which scenario it is (or is not).
  if [ -n "${1:-}" ] && [ "$(g_state_get blind)" = yes ]; then refuse "a blind scenario is injected; run check without a number"; fi
  if [ -n "${1:-}" ]; then nn=$(g_pad "$1") || { usage >&2; exit 2; }; else nn=$(g_state_get injected); fi
  [ -n "$nn" ] || refuse "no scenario is injected; give a number or inject one"
  g_reg_has "$nn" || refuse "scenario $((10#$nn)) is not registered"
  in_prepped "$nn" || refuse "scenario $((10#$nn)) was not prepared"
  blind=$(g_state_get blind)
  G_PHASE=check G_SCEN=$nn
  out=$(G_FAILS=0; "s${nn}_check" 2>&1; echo "rc=$?")
  G_PHASE= G_SCEN=
  rc=$(printf '%s\n' "$out" | tail -n 1 | sed 's/^rc=//')
  out=$(printf '%s\n' "$out" | sed '$d')
  total=$(printf '%s\n' "$out" | grep -c '^check: ')
  bad=$(printf '%s\n' "$out" | grep -c '^check: .*: FAILED$')
  if [ "$blind" = yes ] && [ "$nn" = "$(g_state_get injected)" ]; then
    # A blind run shows no description: they would name the fault.
    if [ "$rc" = 0 ] && [ "$bad" -eq 0 ] && [ "$total" -gt 0 ]; then
      echo "scenario $((10#$nn)): fixed"; return 0
    fi
    echo "not fixed: $bad of $total conditions still fail"; return 1
  fi
  printf '%s\n' "$out"
  if [ "$rc" = 0 ] && [ "$bad" -eq 0 ] && [ "$total" -gt 0 ]; then echo "scenario $((10#$nn)): fixed"; return 0; fi
  echo "scenario $((10#$nn)): not fixed"; return 1
}

# --- reset -------------------------------------------------------------------------

cmd_reset() {
  local nn rc=0 kg=0
  need_cluster
  shift_giveup || return 1
  nn=$(g_state_get injected)
  if [ -n "$nn" ]; then
    if [ "$(g_state_get blind)" = yes ]; then echo "g-gauntlet: resetting the injected scenario"; else echo "g-gauntlet: resetting scenario $((10#$nn))"; fi
    G_PHASE=reset G_SCEN=$nn
    "s${nn}_reset" >"$G_HOME/work/reset-$nn.log" 2>&1 || { rc=1; echo "g-gauntlet: the reset of scenario $((10#$nn)) reported a problem:" >&2; tail -n 20 "$G_HOME/work/reset-$nn.log" >&2; }
    G_PHASE= G_SCEN=
  fi
  # Probe Pods a reader or a check left behind, in every namespace.
  kubectl delete pods -A -l gauntlet.example/probe=true --now --ignore-not-found >/dev/null 2>&1
  if [ "$G_PACK" = core ]; then g_etcd_tidy; fi
  g_known_good || kg=1
  if [ "$rc" -eq 0 ] && [ "$kg" -eq 0 ]; then
    g_state_set injected ""; g_state_set injected_at ""; g_state_set variant ""; g_state_set blind ""
    rm -rf "$G_HOME/shift"
    return 0
  fi
  return 1
}

# --- teardown -----------------------------------------------------------------------

cmd_teardown() {
  local nn
  g_env
  # Remove a cluster only if this state directory made it. Without the marker a cluster
  # named pg-gauntlet is somebody else's (a lab in progress, for example): leave it alone.
  if [ ! -f "$G_HOME/made-cluster" ]; then
    if docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | grep -q .; then
      echo "g-gauntlet: a cluster named $G_CLUSTER exists, but this state directory did not make it; nothing was removed. Remove it yourself if it is not needed: kind delete cluster --name $G_CLUSTER" >&2
      return 1
    fi
    [ -d "$G_HOME" ] && rm -rf "$G_HOME"
    echo "g-gauntlet: torn down: no cluster of this state directory is left, and the state directory is gone"
    return 0
  fi
  if [ -f "$G_HOME/prepped" ] && [ -f "$G_HOME/kubeconfig" ]; then
    for nn in $(cat "$G_HOME/prepped"); do type "s${nn}_teardown" >/dev/null 2>&1 && "s${nn}_teardown" >/dev/null 2>&1; done
  fi
  [ -n "$(g_state_get pack)" ] && type "teardown_$(g_state_get pack)" >/dev/null 2>&1 && "teardown_$(g_state_get pack)" >/dev/null 2>&1
  if [ -x "$G_HOME/bin/kind" ]; then "$G_HOME/bin/kind" delete cluster --name "$G_CLUSTER" >/dev/null 2>&1; fi
  # Whatever the kind binary missed (or the binary being gone): the node containers by label.
  docker ps -a -q --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" | xargs docker rm -f >/dev/null 2>&1
  if docker ps -a --filter "label=io.x-k8s.kind.cluster=$G_CLUSTER" --format '{{.Names}}' | grep -q .; then
    echo "g-gauntlet: the cluster $G_CLUSTER could not be deleted" >&2; return 1
  fi
  # g_home_ok has checked the name of G_HOME, so this removes only the harness's own directory.
  [ -d "$G_HOME" ] && rm -rf "$G_HOME"
  echo "g-gauntlet: torn down: the cluster $G_CLUSTER and the state directory are gone"
}

# --- dispatch -----------------------------------------------------------------------

cmd=$1; shift
case "$cmd" in setup|list|inject|check|reset|blind|shift|teardown) ;; *) usage >&2; exit 2 ;; esac
g_env
g_load_scenarios || { [ "$cmd" = teardown ] || exit 2; }
case "$cmd" in
  setup)    cmd_setup "$@" ;;
  list)     cmd_list "$@" ;;
  inject)   cmd_inject "$@" ;;
  check)    cmd_check "$@" ;;
  reset)    cmd_reset ;;
  blind)    cmd_blind ;;
  shift)    cmd_shift "$@" ;;
  teardown) cmd_teardown ;;
esac
exit $?
