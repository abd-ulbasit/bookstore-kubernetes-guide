#!/usr/bin/env bash
# Customer side, with no network: check an unpacked bundle before anything from
# it is used. PUBKEY is the vendor's public key, received earlier by another
# way; a key that arrives inside the bundle proves nothing.
#   verify.sh BUNDLE_DIR PUBKEY
set -euo pipefail
# A relative key path is read from where you run this, not from inside the
# bundle, which the next line changes into.
case $2 in /*) key=$2 ;; *) key=$PWD/$2 ;; esac
cd "$1"
refuse() { echo "REFUSED: $*" >&2; exit 1; }
# The log is not consulted: an air-gapped customer cannot reach it. What is
# checked is that the holder of the vendor's key signed this list.
cosign verify-blob --key "$key" --bundle SHA256SUMS.sigstore.json --insecure-ignore-tlog=true SHA256SUMS >/dev/null 2>&1 ||
  refuse "the signature does not match SHA256SUMS"
echo "signature: SHA256SUMS is signed with the vendor's key"
sha256sum -c SHA256SUMS >/dev/null 2>&1 || refuse "a file differs from SHA256SUMS: $(sha256sum -c SHA256SUMS 2>/dev/null | grep -v ': OK$' | head -1)"
extra=$(comm -13 <(awk '{print $2}' SHA256SUMS | LC_ALL=C sort) <(find . ! -type d ! -path ./SHA256SUMS ! -path ./SHA256SUMS.sigstore.json | LC_ALL=C sort))
[ -z "$extra" ] || refuse "a file that SHA256SUMS does not list: $extra"
echo "files: $(wc -l <SHA256SUMS | tr -d ' ') match, none unlisted"
n=0
for blob in images/blobs/sha256/*; do
  [ "$(sha256sum "$blob" | cut -d' ' -f1)" = "${blob##*/}" ] || refuse "blob ${blob##*/} does not hash to its name"
  n=$((n+1))
done
while read -r name digest _; do
  [ -f "images/blobs/sha256/${digest#sha256:}" ] || refuse "image $name: $digest is not in the layout"
done <images.lock
echo "images: $(wc -l <images.lock | tr -d ' ') digests present, $n blobs hash to their names"
