#!/usr/bin/env bash
# Customer side: copy every image of a verified bundle into the customer's own
# registry, and write the values that point the chart at it.
#   load.sh BUNDLE_DIR PUSH_ADDRESS PULL_ADDRESS > images.values.yaml
# PUSH_ADDRESS is the registry as seen from here, PULL_ADDRESS as the nodes
# see it. The lab registry speaks plain HTTP; give a real one TLS and a login.
set -euo pipefail
b=$1 push=$2 pull=$3
base= rest=
while read -r name digest keys; do
  oras cp --from-oci-layout "$b/images@$digest" --to-plain-http "$push/bookstore/$name:1.0" </dev/null >/dev/null
  value="{ image: { repository: $pull/bookstore/$name, digest: \"$digest\" } }"
  for k in ${keys//,/ }; do
    case $k in bookstore.*) base+="  ${k#bookstore.}: $value"$'\n' ;; *) rest+="$k: $value"$'\n' ;; esac
  done
done <"$b/images.lock"
printf 'bookstore:\n%s%s' "$base" "$rest"
