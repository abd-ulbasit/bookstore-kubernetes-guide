#!/usr/bin/env bash
# Rebuild the history of the quota program as a git repository.
# Usage: history.sh NEWDIR. Run it through box.sh, or anywhere with git.
# The committer is fixed and takes the author date, so the hashes are the same
# for everyone.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: history.sh NEWDIR}
[ ! -e "$out" ] || { echo "$out already exists" >&2; exit 2; }
git init -q -b main "$out"
cd "$out"
export GIT_COMMITTER_NAME="Platform Team" GIT_COMMITTER_EMAIL=platform@example.invalid
git -c commit.gpgsign=false -c core.hooksPath=/dev/null am -q --committer-date-is-author-date \
  "$here"/quota/history/*.patch
cp "$here/go.mod" .
