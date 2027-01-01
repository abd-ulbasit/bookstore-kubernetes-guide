#!/usr/bin/env bash
# The support collector everyone writes first. DO NOT ship it: it copies
# secrets out of the customer's cluster. The lab shows where they end up.
#   simple-collect.sh KUBECONFIG NAMESPACE OUT_TAR_GZ
set -euo pipefail
export KUBECONFIG=$1
ns=$2 out=$3
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
d=$tmp/dump; mkdir -p "$d/logs"
kubectl -n "$ns" describe deploy,statefulset,job,pod >"$d/describe.txt"
kubectl -n "$ns" get deploy,statefulset,job,pod,configmap -o yaml >"$d/objects.yaml"
kubectl -n "$ns" get secret -o yaml >"$d/secrets.yaml"
for p in $(kubectl -n "$ns" get pod -o name); do
  kubectl -n "$ns" logs "$p" --all-containers >"$d/logs/${p#pod/}.log" 2>&1 || true
done
tar -C "$tmp" -czf "$out" dump
