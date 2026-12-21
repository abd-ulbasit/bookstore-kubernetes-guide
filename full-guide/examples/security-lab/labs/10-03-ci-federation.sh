#!/usr/bin/env bash
# Lab 10.03, CI federation (steps 2e to 2h). Tier A (kind). Nothing reaches a
# cloud account.
#
# What it shows. A CI system and a cluster federate to a cloud the same way: a
# short-lived signed token, a trust condition on its claims, and an issuer whose
# keys the cloud can fetch. The lab reads the cluster's side for real and sets
# GitHub's side beside it.
#   2e  one trust condition written against GitHub's old subject and the same
#       condition written against the numeric IDs, each tried on four token
#       payloads: the old subject, a recycled repository name, a feature branch
#       and GitHub's immutable subject. The payloads are the made-up
#       octo-org/octo-repo of GitHub's documentation. The conditions are
#       evaluated here with bash and jq, not by Google's or Microsoft's engine:
#       the cloud side is cited, not run. The first condition is the deliberate
#       failure of the lab.
#   2f  a Pod with a projected ServiceAccount token for the audience the Azure
#       guide uses, decoded the way the runner-side workflow decodes GitHub's
#       token: issuer, audience, subject and the rest of the payload. The token
#       itself is never printed. Then the ServiceAccount is deleted and created
#       again under the same name: the subject stays the same and the UID in
#       the payload changes, which is the cluster's version of a recycled name.
#   2g  the OIDC discovery document of the cluster and of GitHub's issuer, which
#       is what a cloud reads to find the signing keys.
#   2h  the footprint of the lab.
# The claims of a real GitHub token come from the workflow
# .github/workflows/lab-10-03-runner-side.yml, not from this script: only a real
# Actions run can mint one.
#
# What it creates. One namespace, p10-03-federation, labelled restricted, with a
# ServiceAccount, a default-deny NetworkPolicy and one Pod that carries the
# section 1 baseline (a busybox image pinned by digest). It runs only against a
# kubectl context that starts with kind-, which the harness or the reader made,
# and removes the namespace on exit. The only network use is two GETs of GitHub's
# public discovery document and the pull of the busybox image. It downloads no
# tool: kubectl, jq, curl and docker are the ones on the machine.
set +e

NS=p10-03-federation
# busybox 1.36, pinned by digest (the same image 05.02 and 09.01 use)
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662

# Read commands from stdin, one per line: print each exactly as it runs, then run it.
run() {
  local line
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    printf '$ %s\n' "$line"
    eval "$line" </dev/null 2>&1
  done
  echo
}

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl jq curl; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

kubectl get namespace "$NS" >/dev/null 2>&1 && { echo "refused: namespace $NS already exists" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
cleanup() {
  kubectl delete ns "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# decode FILE: print the payload of the JWT in FILE, and nothing else. The
# middle segment is base64url, so the characters are mapped back before decoding.
decode() { jq -R 'split(".")[1] | gsub("-";"+") | gsub("_";"/") | @base64d | fromjson' "$1"; }

echo '## step 2e: one trust condition, two ways to write it, four tokens (the first condition is the deliberate failure)'
# Made-up payloads in the shape of GitHub's: the names and IDs are the example
# of GitHub's documentation (owner octo-org 123456, repository octo-repo 456789).
mk() { # NAME SUB OWNER_ID REPO_ID REF
  jq -n --arg sub "$2" --arg o "$3" --arg r "$4" --arg ref "$5" '{iss:"https://token.actions.githubusercontent.com", aud:"api://AzureADTokenExchange", sub:$sub, repository:"octo-org/octo-repo", repository_id:$r, repository_owner:"octo-org", repository_owner_id:$o, ref:$ref, ref_type:"branch"}' >"$1.json"
}
mk legacy    'repo:octo-org/octo-repo:ref:refs/heads/main'               123456 456789 refs/heads/main
mk recycled  'repo:octo-org/octo-repo:ref:refs/heads/main'               999000 999001 refs/heads/main
mk feature   'repo:octo-org/octo-repo:ref:refs/heads/feature'            123456 456789 refs/heads/feature
mk immutable 'repo:octo-org@123456/octo-repo@456789:ref:refs/heads/main' 123456 456789 refs/heads/main
# The two conditions. cond_name is what a trust written for the old subject says:
# sub matches 'repo:octo-org/octo-repo:*'. cond_ids pins the numeric IDs and the
# ref, which is what Microsoft requires of a flexible credential for GitHub.
cond_name() { case "$(jq -r .sub "$1")" in 'repo:octo-org/octo-repo:'*) echo allow ;; *) echo deny ;; esac; }
cond_ids() { jq -r 'if .repository_id == "456789" and .repository_owner_id == "123456" and .ref == "refs/heads/main" then "allow" else "deny" end' "$1"; }
run <<'CMD'
jq --version
curl --version | head -1
kubectl version --client
declare -f cond_name cond_ids | sed 's/ *$//'
for f in legacy recycled feature immutable; do jq -r '[input_filename, .sub, .repository_id] | join("  ")' $f.json; done
for f in legacy recycled feature immutable; do printf '%-10s name condition: %-5s id condition: %s\n' $f "$(cond_name $f.json)" "$(cond_ids $f.json)"; done
CMD

echo '## step 2f: the cluster side, a projected ServiceAccount token decoded the same way'
cat >ns.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
cat >sa.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: token-probe-sa
  namespace: $NS
automountServiceAccountToken: false
YAML
cat >probe.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: Pod
metadata:
  name: token-probe
  namespace: $NS
spec:
  serviceAccountName: token-probe-sa
  automountServiceAccountToken: false # the default token is off; the volume below is the only one
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532 # the projected token file is readable by this group
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BUSYBOX # busybox:1.36
      command: ["sleep", "600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 8Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: federation, mountPath: /var/run/secrets/lab, readOnly: true}
  volumes:
    - name: tmp
      emptyDir: {sizeLimit: 8Mi}
    - name: federation
      projected:
        sources:
          - serviceAccountToken:
              audience: api://AzureADTokenExchange # the audience of the Azure guide
              expirationSeconds: 600 # the minimum
              path: token
YAML
run <<'CMD'
kubectl apply -f ns.yaml
kubectl apply -f sa.yaml
kubectl apply -f probe.yaml
kubectl wait --for=condition=Ready pod/token-probe -n $NS --timeout=240s
kubectl exec -n $NS token-probe -- cat /var/run/secrets/lab/token > token.jwt
declare -f decode | sed 's/ *$//'
decode token.jwt | jq -S 'del(.jti)'
decode token.jwt | jq -S '{iss, aud, sub, lifetime_seconds: (.exp - .iat)}'
CMD

echo '## step 2f, continued: the same name after a delete and a create'
run <<'CMD'
kubectl create token token-probe-sa -n $NS --audience api://AzureADTokenExchange > before.jwt
kubectl delete serviceaccount token-probe-sa -n $NS
kubectl apply -f sa.yaml
kubectl create token token-probe-sa -n $NS --audience api://AzureADTokenExchange > after.jwt
for f in before after; do decode $f.jwt | jq -c '{sub, serviceaccount_uid: .["kubernetes.io"].serviceaccount.uid}'; done
CMD

echo '## step 2g: the discovery documents a cloud reads to find the keys'
run <<'CMD'
kubectl get --raw /.well-known/openid-configuration | jq -S '{issuer, id_token_signing_alg_values_supported, subject_types_supported, jwks_uri_present: has("jwks_uri")}'
curl -sS --fail --max-time 30 https://token.actions.githubusercontent.com/.well-known/openid-configuration | jq -S '{issuer, id_token_signing_alg_values_supported, subject_types_supported, jwks_uri_present: has("jwks_uri"), claims_supported: (.claims_supported | length)}'
curl -sS --fail --max-time 30 https://token.actions.githubusercontent.com/.well-known/openid-configuration | jq -r '.claims_supported | join(" ")'
CMD

echo '## step 2h: the footprint of this lab'
run <<'CMD'
ids=$(docker ps -q --filter "label=io.x-k8s.kind.cluster=${ctx#kind-}"); [ -n "$ids" ] && docker stats --no-stream --format 'node container: {{.Name}} {{.MemUsage}} memory, {{.CPUPerc}} cpu' $ids
cat /proc/pressure/memory 2>/dev/null || true
CMD

echo '## done'
