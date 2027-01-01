#!/usr/bin/env bash
# Package one release of the product.
#   release.sh VERSION MODE OUTDIR
# MODE says which schema changes the package carries:
#   cumulative  every change up to VERSION, in order (safe from any version)
#   gated       the first release's schema plus VERSION's change, and a
#               pre-upgrade check that refuses if the step between is missing
#   naive       the same two files and no check (what goes wrong)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
version=$1 mode=$2 out=$3
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/ship-to-customer" "$tmp/bookstore/helm" "$out"
cp -R "$here/chart" "$tmp/ship-to-customer/chart"
cp -R "$here/../bookstore/helm/bookstore" "$tmp/bookstore/helm/bookstore"
chart=$tmp/ship-to-customer/chart
rm -rf "$chart/charts" "$chart/Chart.lock" "$chart/files"
mkdir -p "$chart/files/migrations"
case $mode in
  cumulative) for r in 1.0 1.1 1.2; do
      cp "$here/releases/$r"/migrations/*.sql "$chart/files/migrations/"
      [ "$r" = "$version" ] && break
    done ;;
  gated|naive)
    cp "$here"/releases/1.0/migrations/*.sql "$here/releases/$version"/migrations/*.sql "$chart/files/migrations/"
    [ "$mode" = gated ] && cp "$here/releases/$version/requires" "$here/releases/$version/stop-at" \
      "$here/releases/$version/provides" "$chart/files/" ;;
  *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
helm dependency build "$chart" >/dev/null
helm package "$chart" --version "$version.0" --app-version "$version" -d "$out" >/dev/null
echo "$out/bookstore-product-$version.0.tgz"
