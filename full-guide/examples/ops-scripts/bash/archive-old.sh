#!/usr/bin/env bash
# Archive *.log files older than DAYS from SRC into DEST as gzip files, then
# remove each original. Safe to run twice: a file already archived with the same
# content is only removed from SRC, and an archive is written under a temporary
# name and renamed into place. A file whose name is already archived with
# different content is a conflict: it is left in SRC, the archive is not
# touched, and the script exits 1 at the end. --dry-run prints every step and
# changes nothing.
#
#   archive-old.sh [--dry-run] SRC DEST DAYS
set -euo pipefail

usage() { echo "usage: ${0##*/} [--dry-run] SRC DEST DAYS" >&2; exit 2; }

dry_run=0
if [[ ${1:-} == --dry-run ]]; then dry_run=1; shift; fi
(( $# == 3 )) || usage
src=$1 dest=$2 days=$3
[[ -d $src ]] || { echo "no such directory: $src" >&2; exit 2; }
[[ $days =~ ^[0-9]+$ ]] || { echo "DAYS must be a whole number: $days" >&2; exit 2; }

# Every destructive step goes through act, so --dry-run covers all of them.
act() {
  if (( dry_run )); then printf 'dry-run: %s\n' "$*"; else "$@"; fi
}

# The scratch directory sits next to the archives, so the final mv stays on one
# filesystem and is atomic. The traps remove it on success, error and signal.
# Bash runs a signal's trap when the command in progress finishes.
work=
cleanup() { [[ -z $work ]] || rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

archive_one() { # FILE TARGET: gzip into the scratch directory, then rename into place
  gzip -c -- "$1" > "$work/${1##*/}.gz"
  mv -- "$work/${1##*/}.gz" "$2"
}

act mkdir -p -- "$dest"
(( dry_run )) || work=$(mktemp -d -- "$dest/.work.XXXXXX")

archived=0 removed=0 conflicts=0
while IFS= read -r -d '' file; do
  name=${file##*/}
  target=$dest/$name.gz
  if [[ -f $target ]]; then
    if gzip -dc -- "$target" | cmp -s -- - "$file"; then
      echo "already archived: $name"
    else
      echo "conflict: $name"
      conflicts=$((conflicts + 1))
      continue
    fi
  else
    echo "archiving: $name"
    act archive_one "$file" "$target"
    archived=$((archived + 1))
  fi
  act rm -- "$file"
  removed=$((removed + 1))
done < <(find "$src" -maxdepth 1 -type f -name '*.log' -mtime "+$days" -print0)

kept=$(find "$src" -maxdepth 1 -type f -name '*.log' | wc -l)
echo "archived=$archived removed=$removed kept=$kept dry_run=$dry_run"
if (( conflicts )); then
  echo "$conflicts file(s) share a name with an archive of different content; left in $src" >&2
  exit 1
fi
