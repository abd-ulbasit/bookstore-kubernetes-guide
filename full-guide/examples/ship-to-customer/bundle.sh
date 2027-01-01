#!/usr/bin/env bash
# Vendor side. Build one file that holds a release: the chart, every image of
# the list in an OCI layout, the sizes, what an administrator applies, and a
# signed list of checksums.
#   bundle.sh CHART_TGZ IMAGES_TXT OWN_REGISTRY PLATFORM COSIGN_KEY OUT_TAR
# OWN_REGISTRY is where the vendor's build pushed its own images (plain HTTP).
# PLATFORM is one os/arch: copying one platform of a multi-platform image gives
# it that platform's digest, not the index digest the source file pins, so the
# digests to install by are the ones in images.lock.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
chart=$1 list=$2 own=$3 platform=$4 key=$5 out=$6
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
b=$tmp/bundle; mkdir -p "$b"
cp "$chart" "$b/chart.tgz"
cp -R "$here/sizes" "$here/admin" "$b/"
: >"$b/images.lock"
while read -r name source keys; do
  case $name in ''|\#*) continue ;; esac
  # The vendor's own images come from its registry; the rest are pinned.
  from=(); case $source in bookstore/*) from=(--from-plain-http); source=$own/$source ;; esac
  oras cp ${from[@]+"${from[@]}"} --platform "$platform" "$source" --to-oci-layout "$b/images:$name" </dev/null >/dev/null
  echo "$name $(oras resolve --oci-layout "$b/images:$name" </dev/null) $keys" >>"$b/images.lock"
done <"$list"
(cd "$b" && find . ! -type d ! -path ./SHA256SUMS ! -path ./SHA256SUMS.sigstore.json | LC_ALL=C sort | while read -r f; do sha256sum "$f"; done >SHA256SUMS)
COSIGN_PASSWORD="${COSIGN_PASSWORD:-}" cosign sign-blob --yes --key "$key" --use-signing-config=false --tlog-upload=false \
  --bundle "$b/SHA256SUMS.sigstore.json" "$b/SHA256SUMS" >/dev/null 2>&1
COPYFILE_DISABLE=1 tar -C "$b" -cf "$out" .
