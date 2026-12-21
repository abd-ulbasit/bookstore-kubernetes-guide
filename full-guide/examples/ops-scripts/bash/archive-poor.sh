#!/bin/bash
# DELIBERATELY POOR: the script the chapter runs shellcheck on. Do not use it.
# It gzips *.log files older than DAYS from SRC into DEST, then removes them.

SRC=$1
DEST=$2
DAYS=$3
TMP=/tmp/archive-work

count_files() {
  local n=$(ls $1 | wc -l)
  echo $n
}

cd $SRC
mkdir -p $DEST $TMP

count=0
for f in `ls $SRC | grep '\.log$'`; do
  if [ -n "`find $SRC/$f -mtime +$DAYS`" ]; then
    gzip -c $SRC/$f > $TMP/$f.gz
    mv $TMP/$f.gz $DEST/$f.gz
    rm $SRC/$f
    count=$((count + 1))
  fi
done

echo "archived $count files, $(count_files $DEST) in $DEST"
rm -rf $TMP/*
