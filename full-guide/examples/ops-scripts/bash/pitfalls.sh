#!/usr/bin/env bash
# shellcheck disable=SC2016  # the single quotes are intended: bash -c expands them
# Where set -e does not stop a script. Each case runs in a fresh bash with
# errexit and pipefail set, and prints the exit status and what it printed.
# Used by the 08.08 lab.

try() { # NAME CODE
  local out rc
  out=$(bash -c "set -eo pipefail; $2" 2>&1); rc=$?
  out=${out//$'\n'/ }
  printf '%-34s exit=%s printed=%s\n' "$1" "$rc" "${out:-nothing}"
}

try 'a function called plainly'    'f() { false; echo went-on; }; f'
try 'the same call, in an if'      'f() { false; echo went-on; }; if f; then echo passed; fi'
try 'false in an && list'          'false && echo x; echo went-on'
try 'first stage of a pipeline'    'false | cat; echo went-on'
try 'the same, without pipefail'   'set +o pipefail; false | cat; echo went-on'
try 'substitution in an argument'  'echo "[$(false)]"; echo went-on'
try 'substitution in an assignment' 'v=$(false); echo went-on'
try 'local v=$(false)'             'f() { local v=$(false); echo went-on; }; f'
try 'local v; v=$(false)'          'f() { local v; v=$(false); echo went-on; }; f'
