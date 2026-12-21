#!/usr/bin/env bats
# Tests for archive-old.sh. Each test gets its own temporary directories.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../archive-old.sh"
  SRC="$BATS_TEST_TMPDIR/src"
  DEST="$BATS_TEST_TMPDIR/dest"
  mkdir -p "$SRC"
  age old.log 5
  age "old with space.log" 5
  age new.log 0
  echo keep > "$SRC/notes.txt"
}

# contains TEXT: fail the test unless the output of the last run has TEXT. The
# [[ ]] form does not fail a test on old bash versions, so this uses grep.
contains() { grep -qF -- "$1" <<<"$output"; }

# age FILE DAYS: create FILE in SRC with a modification time DAYS days ago.
age() {
  echo "content of $1" > "$SRC/$1"
  if (( $2 > 0 )); then
    touch -d "$2 days ago" "$SRC/$1" 2>/dev/null || touch -t "$(date -v-"$2"d +%Y%m%d%H%M)" "$SRC/$1"
  fi
}

@test "old logs are archived and removed, new logs and other files stay" {
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  [ -f "$DEST/old.log.gz" ]
  [ -f "$DEST/old with space.log.gz" ]
  [ ! -e "$SRC/old.log" ]
  [ -e "$SRC/new.log" ]
  [ -e "$SRC/notes.txt" ]
  [ "$(gzip -dc "$DEST/old.log.gz")" = "content of old.log" ]
}

@test "a second run changes nothing" {
  "$SCRIPT" "$SRC" "$DEST" 2
  before=$(find "$SRC" "$DEST" -type f | sort | xargs ls -l | awk '{print $5, $NF}')
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "archived=0 removed=0"
  after=$(find "$SRC" "$DEST" -type f | sort | xargs ls -l | awk '{print $5, $NF}')
  [ "$before" = "$after" ]
}

@test "a run that stopped after archiving finishes by removing the original" {
  mkdir -p "$DEST"
  gzip -c "$SRC/old.log" > "$DEST/old.log.gz"
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "already archived: old.log"
  [ ! -e "$SRC/old.log" ]
}

@test "--dry-run prints each step and changes nothing" {
  run "$SCRIPT" --dry-run "$SRC" "$DEST" 2
  [ "$status" -eq 0 ]
  contains "dry-run: rm -- $SRC/old.log"
  contains "dry_run=1"
  [ -e "$SRC/old.log" ]
  [ ! -e "$DEST" ]
}

@test "a failing gzip leaves no scratch directory and does not remove the original" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/gzip"
  chmod +x "$BATS_TEST_TMPDIR/bin/gzip"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -ne 0 ]
  [ -e "$SRC/old.log" ]
  [ -z "$(find "$DEST" -name '.work.*')" ]
}

@test "bad arguments are refused with status 2" {
  run "$SCRIPT" "$SRC" "$DEST" soon
  [ "$status" -eq 2 ]
  run "$SCRIPT" "$SRC"
  [ "$status" -eq 2 ]
  run "$SCRIPT" "$BATS_TEST_TMPDIR/missing" "$DEST" 2
  [ "$status" -eq 2 ]
}

@test "a file whose name is already archived with other content is kept, not archived over" {
  mkdir -p "$DEST"
  echo "an earlier file with this name" | gzip -c > "$DEST/old.log.gz"
  run "$SCRIPT" "$SRC" "$DEST" 2
  [ "$status" -eq 1 ]
  contains "conflict: old.log"
  [ -e "$SRC/old.log" ]
  [ "$(gzip -dc "$DEST/old.log.gz")" = "an earlier file with this name" ]
  [ ! -e "$SRC/old with space.log" ]
}

@test "a TERM during gzip exits 143 and leaves no scratch directory" {
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nsleep 2\n' > "$BATS_TEST_TMPDIR/bin/gzip"
  chmod +x "$BATS_TEST_TMPDIR/bin/gzip"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" "$SCRIPT" "$SRC" "$DEST" 2 >/dev/null 2>&1 3>&- &
  pid=$!
  sleep 1
  kill -TERM "$pid"
  status=0
  wait "$pid" || status=$?
  [ "$status" -eq 143 ]
  [ -e "$SRC/old.log" ]
  [ -z "$(find "$DEST" -name '.work.*')" ]
}
