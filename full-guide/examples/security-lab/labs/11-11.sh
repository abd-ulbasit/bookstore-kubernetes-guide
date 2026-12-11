#!/usr/bin/env bash
# Chapter 11.11: secret delivery patterns. Tier A (kind).
#
# One Bookstore database Secret, delivered four ways, then asked the same
# question of each: what is left in etcd?
#   1. SOPS with an age key, decrypted by KSOPS inside `kustomize build`
#   2. Sealed Secrets, with the controller key backed up, lost and restored
#   3. External Secrets Operator reading Vault, plus a Password generator and a
#      PushSecret that writes a cluster-made value back into Vault
#   4. The Secrets Store CSI driver with the Vault provider, with and without
#      the sync to a Kubernetes Secret
# Then Vault Transit (encrypt, rotate, rewrap, and a DEK wrapped by a KEK),
# Vault JWT auth with the claims a GitHub Actions job presents (the token is
# signed by the lab, not by GitHub), and the same Transit steps on OpenBao.
#
# It runs only against a kind cluster you own: the kubectl context must start
# with kind-. It creates ten namespaces named p11-11-*. Nine are labelled
# restricted. p11-11-csi is labelled privileged, because the CSI driver's node
# plugin is a privileged container with hostPath mounts, and the namespace has
# an entry in security/namespace-exceptions.yaml. It also creates cluster-scoped
# CRDs, RBAC and one CSIDriver, all from the pinned charts. It deletes
# everything it created when it ends. Nothing reaches a cloud. Vault runs in dev
# mode (root token "root", in memory, plain HTTP), the same deliberate exception
# 11.05 makes. The lab fetches its tools and charts from GitHub and the chart
# repositories and checks each against a pinned SHA-256. Its images come from
# Docker Hub, GHCR and registry.k8s.io, each pinned by digest.
#
# Needs: bash, curl, tar, openssl, base64, sed, grep, kubectl, helm, and a kind
# cluster. Tools are fetched for linux-amd64, linux-arm64 and darwin-arm64.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

SENT=lab-sentinel-7f3a91         # the Bookstore database password in this lab
NEWPW=lab-sentinel-rotated-2c4d  # its value after rotation
IMG_BUSYBOX='docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # 1.36
ALL_NS="p11-11-sops p11-11-sealed p11-11-sealed-ctl p11-11-vault p11-11-eso p11-11-eso-app p11-11-csi p11-11-csi-file p11-11-csi-sync p11-11-bao"
V="kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root"

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin charts
export PATH="$work/bin:$PATH"
have_cluster=0
owns_cluster_scoped=0   # set once step 3 has shown no CRD or CSIDriver of these charts exists

# foreign KIND NAME: succeeds when the object exists and was not installed by an
# earlier p11-11 Helm release. Cleanup deletes only what this lab installed.
foreign() {
  local ns
  kubectl get "$1" "$2" >/dev/null 2>&1 || return 1
  ns=$(kubectl get "$1" "$2" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-namespace}' 2>/dev/null)
  case "$ns" in p11-11-*) return 1 ;; esac
  return 0
}

cleanup() {
  if [ "$have_cluster" = 1 ]; then
    echo '## cleanup: remove what this run created'
    for k in pushsecret externalsecret secretstore; do
      kubectl -n p11-11-eso-app delete $k --all --wait=true --timeout=40s >/dev/null 2>&1
      for o in $(kubectl -n p11-11-eso-app get $k -o name 2>/dev/null); do kubectl -n p11-11-eso-app patch $o --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; done
    done
    kubectl -n p11-11-eso-app delete passwords.generators.external-secrets.io --all --timeout=30s >/dev/null 2>&1
    for r in "sealed-secrets-controller p11-11-sealed-ctl" "external-secrets p11-11-eso" "vault-csi p11-11-csi" "csi-driver p11-11-csi" "vault p11-11-vault"; do
      set -- $r
      helm uninstall "$1" -n "$2" --wait --timeout 120s >/dev/null 2>&1
    done
    kubectl delete ns $ALL_NS --ignore-not-found --wait=false >/dev/null 2>&1
    if [ "$owns_cluster_scoped" = 1 ]; then
      kubectl delete crd sealedsecrets.bitnami.com secretproviderclasses.secrets-store.csi.x-k8s.io secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io --ignore-not-found >/dev/null 2>&1
      kubectl delete csidriver secrets-store.csi.k8s.io --ignore-not-found >/dev/null 2>&1
      until_ok 90 "! kubectl get crd -o name | grep -qE 'external-secrets.io|bitnami.com|secrets-store.csi'"
      echo "cluster-scoped objects of the four charts left behind:"
      kubectl get crd,clusterrole,clusterrolebinding,csidriver -o name 2>/dev/null | grep -E 'sealedsecret|sealed-secrets|secretprovider|secrets-store|vault-csi|external-secrets|externalsecret|pushsecret|generators.external'; echo "(end of list)"
    else
      echo "cluster-scoped objects left alone: step 3 did not clear them for this run"
    fi
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# Wait up to 300 seconds for p11-11 namespaces from an earlier run to finish
# terminating.
gone_wait() {
  local left i
  for i in $(seq 1 60); do
    left=$(kubectl get ns $ALL_NS --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$left" = 0 ] && return 0
    sleep 5
  done
  return 1
}

# Pod names without their generated suffix, with READY and STATUS.
podlist() { kubectl -n "$1" get pods --no-headers | awk '{n=$1; sub(/-[a-z0-9]+-[a-z0-9]+$/,"",n); sub(/-[a-z0-9]{5}$/,"",n); print n, $2, $3}'; }

# Wait for a shell test to pass: until SECONDS "test"
until_ok() { local t=$1 i; shift; for i in $(seq 1 "$t"); do eval "$*" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# A namespace labelled restricted for enforce, audit and warn.
restricted_ns() {
  cat <<YAML | kubectl apply -f - 2>&1
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
}

deny_all() {
  cat <<YAML | kubectl apply -f - 2>&1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $1
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
YAML
}

# The consumer Pod: the Bookstore's catalog reading the database Secret from a
# volume. $1 namespace, $2 pod name, $3 volume entry (a list item, 4 spaces
# indent), $4 optional env list item lines (8 spaces indent).
consumer() {
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: $1
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: $2
  namespace: $1
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $IMG_BUSYBOX
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 16Mi
        limits:
          memory: 32Mi
${4:+      env:
$4}      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
$3
YAML
}

sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# fetch URL DEST WANT: download, then compare with the published SHA-256.
fetch() {
  local url=$1 dest=$2 want=$3 got i
  for i in 1 2 3; do curl -fsSL -o "$dest" "$url" && break; sleep 3; done
  got=$(sha_of "$dest")
  if [ "$got" = "$want" ]; then echo "sha256 ok  $want  $(basename "$dest")"; return 0; fi
  echo "sha256 MISMATCH for $(basename "$dest"): got $got, want $want" >&2
  return 1
}

# chart NAME REPO VERSION WANT: helm pull, then compare the archive's SHA-256.
chart() {
  local i
  for i in 1 2 3; do helm pull "$1" --repo "$2" --version "$3" -d charts >/dev/null 2>&1 && break; sleep 5; done
  local got; got=$(sha_of "charts/$1-$3.tgz" 2>/dev/null)
  if [ "$got" = "$4" ]; then echo "sha256 ok  $4  $1-$3.tgz"; return 0; fi
  echo "sha256 MISMATCH for $1-$3.tgz: got ${got:-nothing}, want $4" >&2
  rm -f "charts/$1-$3.tgz"
  return 1
}

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) plat=linux-amd64; ksops_plat=Linux_x86_64 ;;
  Linux-aarch64|Linux-arm64) plat=linux-arm64; ksops_plat=Linux_arm64 ;;
  Darwin-arm64) plat=darwin-arm64; ksops_plat=Darwin_arm64 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

# Published SHA-256 values: the release's checksum file where the project
# publishes one (sops, kubeseal, ksops, kustomize), and the digest GitHub shows
# for the release asset (age). Charts: the repository index digest, and for
# External Secrets the digest of the release asset.
case "$plat" in
  linux-amd64)
    SHA_SOPS=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
    SHA_AGE=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
    SHA_KUBESEAL=666b5db6788ad1dedb56e2d97064e1cc3779aa77bbd6f4b56b62beeb1941ed79
    SHA_KSOPS=9641e03a301bf2fc4b98d0e837a0351e1ca443ecd7a68b25e6af2149fbb2ef30
    SHA_KUSTOMIZE=cb9e31198d3f63b44848bd0afc4c8efc56e6cfef9c93a4a39a211940e6decd61 ;;
  linux-arm64)
    SHA_SOPS=53b0abacd38ef1b12a66d6c100956691b9cefce018d91f81e73ddf7438b94d77
    SHA_AGE=2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436
    SHA_KUBESEAL=8a73c0b252f6c0e8752a7a749da51f55a6e99dc5603e3bd29ed3c00ff9e82db2
    SHA_KSOPS=c7bb562cc2d580a1decc6c77a35e4d35575fb01ca003425726004ecd13dc1cb5
    SHA_KUSTOMIZE=9867b76482cfc6d25b546abc1d2b5a32bd137505aba640649b4b378f64f6d68f ;;
  darwin-arm64)
    SHA_SOPS=b97c0d434aab577dc40310e8d22ff9e45eef4c80638ab978daae9b4681c59286
    SHA_AGE=4df1e454ac5385da12332df159e74c1c834cd59aac80dc084d0dcac3a9ce4876
    SHA_KUBESEAL=4f9ce57bb69c419f1a94e88e0d2d5755b395f7926e34d99bf91bc8e084e27ae4
    SHA_KSOPS=8fd97fe1dd4acd96cfd3fc286915d564e445aeeec99c39f4902f2da58d64199e
    SHA_KUSTOMIZE=4cbb08e209d8fff47cd60bfb6407daaf5ee699f9b9295849a1065024fac2d1ef ;;
esac
SHA_CHART_SEALED=1ed23bb224652aa6c8477979d4bddccd207205b27b12b120f62f360890c80606
SHA_CHART_VAULT=df4c37fac32496892ff1e1d6fd7954d3a402cc7b1b2b4c2226af11b8a57564c4
SHA_CHART_ESO=4b584136b7311c0af8c8719d377cc5b1a7ef12c2de18f1fdb30614eab75bdeb3
SHA_CHART_CSI=edd883f72bc915ca37c0cf0ca303de47ec15a13b281dd80282a2be271d322738

# Images, all pinned by digest.
VAULT_IMG='2.0.4@sha256:5be49781ecf78bfe775c5309c6a4d9f4e9e040b6c885c99eb2b12fb69855e1a2'
VAULT_CSI_IMG='1.7.4@sha256:6510bbc21b3e39e3f201b726b60bd25ed06fddfb7c6bc044ffff17c5e9958d3c'
ESO_IMG='v2.12.0@sha256:7a3c4f7e038fa0f86a3172da19b9388f3f4d846e87e9994ee3474c5b72a9330d'
SEALED_IMG='0.41.2@sha256:e63ec6ec2b12a471bf781081bd370a93ca7b7b3999e5b9243341379aeb801d0b'
CSI_DRIVER_IMG='v1.6.2@sha256:939ef17f3840e0902fe5d6d16574bdc2e70636994ca0107f52bb3b9bc67df081'
CSI_CRDS_IMG='v1.6.2@sha256:e3fc331a603b4e14a6acc8e897c78b6170c4ca40e1759f58fc122e5df71c89e5'
CSI_REG_IMG='v2.16.0@sha256:ab482308a4921e28a6df09a16ab99a457e9af9641ff44fb1be1a690d07ce8b70'
CSI_LIVE_IMG='v2.18.0@sha256:c4cc074199c045dd73ab85f28897e2a32f4d6f38ffdba4f3b13b8007ccbd3570'
BAO_IMG='ghcr.io/openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9'

echo '## part 0: tools and charts, each checked against its published SHA-256'
echo '## step 1: download the tools at pinned releases'
fetch "https://github.com/getsops/sops/releases/download/v3.13.3/sops-v3.13.3.${plat/-/.}" bin/sops "$SHA_SOPS" && chmod +x bin/sops
fetch "https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-$plat.tar.gz" age.tgz "$SHA_AGE" && tar -xzf age.tgz -C bin --strip-components=1 age/age age/age-keygen
fetch "https://github.com/bitnami/sealed-secrets/releases/download/v0.41.2/kubeseal-0.41.2-$plat.tar.gz" kubeseal.tgz "$SHA_KUBESEAL" && tar -xzf kubeseal.tgz -C bin kubeseal
fetch "https://github.com/viaduct-ai/kustomize-sops/releases/download/v4.5.1/ksops_4.5.1_$ksops_plat.tar.gz" ksops.tgz "$SHA_KSOPS" && tar -xzf ksops.tgz -C bin ksops
fetch "https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.3/kustomize_v5.8.3_${plat/-/_}.tar.gz" kustomize.tgz "$SHA_KUSTOMIZE" && tar -xzf kustomize.tgz -C bin kustomize
echo
run <<'CMD'
sops --version 2>&1 | head -1; age --version; kubeseal --version; kustomize version; helm version --short
CMD

echo '## step 2: pull the four charts at pinned versions'
# A chart that does not match its published digest stops the script (exit 2).
chart sealed-secrets https://bitnami.github.io/sealed-secrets 2.22.0 "$SHA_CHART_SEALED" || exit 2
chart vault https://helm.releases.hashicorp.com 0.34.1 "$SHA_CHART_VAULT" || exit 2
chart secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts 1.6.2 "$SHA_CHART_CSI" || exit 2
chart external-secrets https://charts.external-secrets.io 2.12.0 "$SHA_CHART_ESO" || {
  curl -fsSL -o charts/external-secrets-2.12.0.tgz https://github.com/external-secrets/external-secrets/releases/download/helm-chart-2.12.0/external-secrets-2.12.0.tgz
  if [ "$(sha_of charts/external-secrets-2.12.0.tgz 2>/dev/null)" = "$SHA_CHART_ESO" ]; then
    echo "sha256 ok  $SHA_CHART_ESO  external-secrets-2.12.0.tgz (release asset)"
  else
    rm -f charts/external-secrets-2.12.0.tgz
    echo "sha256 MISMATCH for external-secrets-2.12.0.tgz (release asset); stopping" >&2
    exit 2
  fi
}
echo
for f in sops age kubeseal ksops kustomize; do command -v $f >/dev/null || { echo "tool $f missing; stopping" >&2; exit 2; }; done

echo '## part 0b: the cluster'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
have_cluster=1
echo '## step 3: no p11-11 namespace from an earlier run is left'
found=0
for o in crd/sealedsecrets.bitnami.com crd/secretproviderclasses.secrets-store.csi.x-k8s.io crd/secretproviderclasspodstatuses.secrets-store.csi.x-k8s.io csidriver/secrets-store.csi.k8s.io $(kubectl get crd -o name 2>/dev/null | grep -E '\.external-secrets\.io$'); do
  if foreign "${o%%/*}" "${o#*/}"; then echo "refused: $o already exists and is not from a p11-11 install" >&2; found=1; fi
done
if [ "$found" = 1 ]; then
  echo "this lab installs Sealed Secrets, the Secrets Store CSI driver and External Secrets and deletes their cluster-scoped objects at the end; use a cluster without them" >&2
  exit 2
fi
owns_cluster_scoped=1
kubectl delete ns $ALL_NS --ignore-not-found --wait=false >/dev/null 2>&1
if gone_wait; then echo 'none left'; else echo 'a p11-11 namespace is still terminating after 300 seconds; rerun later' >&2; exit 2; fi
echo

# ---------------------------------------------------------------------------
echo '## part 1: SOPS with an age key, delivered by KSOPS'
restricted_ns p11-11-sops >/dev/null
deny_all p11-11-sops >/dev/null

echo '## step 4: an age key pair. The private key stays in this directory and is never printed'
run <<'CMD'
age-keygen -o age.key 2>&1 | cut -c1-24
printf 'recipient prefix: %s, length %s\n' "$(age-keygen -y age.key | cut -c1-8)" "$(age-keygen -y age.key | wc -c | tr -d ' ')"
grep -c '^AGE-SECRET-KEY' age.key
CMD
export SOPS_AGE_KEY_FILE="$work/age.key"
R1=$(age-keygen -y age.key)

mkdir -p sops && cd sops
cat >.sops.yaml <<YAML
creation_rules:
  - path_regex: secret.*\.yaml\$
    encrypted_regex: '^(data|stringData)\$'
    age: $R1
YAML
cat >secret.yaml <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: bookstore-db
  namespace: p11-11-sops
type: Opaque
stringData:
  POSTGRES_USER: bookstore
  POSTGRES_PASSWORD: $SENT
  POSTGRES_DB: bookstore
YAML

echo '## step 5: encrypt the values, leave the keys and metadata readable'
run <<'CMD'
cut -c1-60 .sops.yaml | sed 's/age1pq1[a-z0-9]*/age1pq1.../'
sops encrypt secret.yaml > secret.enc.yaml
grep -c "$SENT" secret.enc.yaml
grep -E '^(apiVersion|kind|type|stringData|    name|    namespace|    POSTGRES_[A-Z]+):|^sops:|^    (encrypted_regex|mac|version):' secret.enc.yaml | cut -c1-72
CMD

echo '## step 6: KSOPS decrypts inside kustomize build, in CI memory; the cluster gets a plain Secret'
cat >gen.yaml <<'YAML'
apiVersion: viaduct.ai/v1
kind: ksops
metadata:
  name: bookstore-db
  annotations:
    config.kubernetes.io/function: |
      exec:
        path: ksops
files:
  - ./secret.enc.yaml
YAML
cat >kustomization.yaml <<'YAML'
generators:
  - gen.yaml
YAML
run <<'CMD'
kustomize build --enable-alpha-plugins --enable-exec . | grep -E '^(kind|  name|  namespace)|POSTGRES_PASSWORD'
CMD

echo '## step 7 (deliberate failure): a job without the private key cannot build the manifests'
run <<'CMD'
SOPS_AGE_KEY_FILE=/dev/null kustomize build --enable-alpha-plugins --enable-exec . 2>&1 | head -3 | cut -c1-200
CMD

echo '## step 8: apply the built Secret and read it from a Pod'
run <<'CMD'
kustomize build --enable-alpha-plugins --enable-exec . | kubectl apply -f -
CMD
consumer p11-11-sops catalog '    - name: db
      secret:
        secretName: bookstore-db' > catalog.yaml
run <<'CMD'
kubectl apply -f catalog.yaml && kubectl -n p11-11-sops wait --for=condition=Ready pod/catalog --timeout=120s
CMD
run <<'CMD'
kubectl -n p11-11-sops exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD
CMD

echo '## step 9: add a second recipient, then remove it: what removal does and does not do'
age-keygen -o ../age2.key >/dev/null 2>&1
R2=$(age-keygen -y ../age2.key)
sed -i.bak "s|age: .*|age: $R1,$R2|" .sops.yaml && rm -f .sops.yaml.bak
run <<'CMD'
sops updatekeys -y secret.enc.yaml >/dev/null 2>&1; echo "updatekeys exit=$?"
grep -c 'recipient:' secret.enc.yaml
cp secret.enc.yaml secret.with-two.enc.yaml
SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.enc.yaml
CMD
sed -i.bak "s|age: .*|age: $R1|" .sops.yaml && rm -f .sops.yaml.bak
run <<'CMD'
sops updatekeys -y secret.enc.yaml >/dev/null 2>&1; echo "updatekeys exit=$?"
grep -c 'recipient:' secret.enc.yaml
CMD
echo '## step 10 (deliberate failure): the removed recipient against the new file'
run <<'CMD'
SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.enc.yaml 2>&1 | head -2 | cut -c1-160
CMD
echo '## step 11: the removed recipient against the copy that was already committed'
run <<'CMD'
SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.with-two.enc.yaml
CMD
echo '## step 11b: removing a recipient keeps the data key; rotating the data key changes every encrypted value'
run <<'CMD'
diff <(grep POSTGRES_PASSWORD secret.with-two.enc.yaml) <(grep POSTGRES_PASSWORD secret.enc.yaml) >/dev/null && echo 'password line after removal: identical to the committed copy'
sops rotate -i secret.enc.yaml; echo "rotate exit=$?"
diff <(grep POSTGRES_PASSWORD secret.with-two.enc.yaml) <(grep POSTGRES_PASSWORD secret.enc.yaml) >/dev/null || echo 'password line after rotate: differs from the committed copy'
CMD
cd "$work"

# ---------------------------------------------------------------------------
echo '## part 2: Sealed Secrets, and the loss of the controller key'
restricted_ns p11-11-sealed-ctl >/dev/null
restricted_ns p11-11-sealed >/dev/null
deny_all p11-11-sealed >/dev/null

echo '## step 12: install the controller from the verified chart, image pinned by digest'
run <<CMD
helm install sealed-secrets-controller charts/sealed-secrets-2.22.0.tgz -n p11-11-sealed-ctl \\
  --set-string fullnameOverride=sealed-secrets-controller \\
  --set image.tag='$SEALED_IMG' --wait --timeout 240s | head -6
CMD
run <<'CMD'
kubectl -n p11-11-sealed-ctl get pods
kubectl -n p11-11-sealed-ctl get secret -l sealedsecrets.bitnami.com/sealed-secrets-key --no-headers | wc -l | tr -d ' '
CMD

echo '## step 13: seal the Secret offline with the controller public certificate'
run <<'CMD'
kubeseal --controller-name sealed-secrets-controller --controller-namespace p11-11-sealed-ctl --fetch-cert > pub.pem; echo "cert exit=$?"
head -1 pub.pem
kubectl create secret generic bookstore-db -n p11-11-sealed --dry-run=client -o yaml \
  --from-literal=POSTGRES_USER=bookstore --from-literal=POSTGRES_PASSWORD="$SENT" --from-literal=POSTGRES_DB=bookstore \
  | kubeseal --cert pub.pem --format yaml > sealed.yaml
grep -c "$SENT" sealed.yaml
grep -E '^(apiVersion|kind):|^  name:|^  namespace:|^    (POSTGRES_[A-Z]+):' sealed.yaml | cut -c1-72
CMD

echo '## step 14: apply the SealedSecret; the controller makes the Secret'
run <<'CMD'
kubectl apply -f sealed.yaml
until_ok 60 "kubectl -n p11-11-sealed get secret bookstore-db"
kubectl -n p11-11-sealed get sealedsecret,secret
CMD
consumer p11-11-sealed catalog '    - name: db
      secret:
        secretName: bookstore-db' > catalog-sealed.yaml
run <<'CMD'
kubectl apply -f catalog-sealed.yaml && kubectl -n p11-11-sealed wait --for=condition=Ready pod/catalog --timeout=120s
kubectl -n p11-11-sealed exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD
CMD

echo '## step 15 (deliberate failure): the strict scope binds name and namespace, so a renamed copy does not unseal'
sed 's/^  name: bookstore-db/  name: renamed-db/; s/^      name: bookstore-db/      name: renamed-db/' sealed.yaml > sealed-renamed.yaml
run <<'CMD'
kubectl apply -f sealed-renamed.yaml
sleep 8
kubectl -n p11-11-sealed get secret renamed-db 2>&1 | head -2
kubectl -n p11-11-sealed get sealedsecret renamed-db -o jsonpath='{.status.conditions[*].type}{" "}{.status.conditions[*].status}{"\n"}{.status.conditions[*].message}{"\n"}' | cut -c1-200
CMD
kubectl -n p11-11-sealed delete sealedsecret renamed-db --ignore-not-found >/dev/null 2>&1

echo '## step 16: back up the controller key, then lose the cluster state'
run <<'CMD'
kubectl -n p11-11-sealed-ctl get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml | sed '/^ *\(uid\|resourceVersion\|creationTimestamp\): /d' > sealed-key-backup.yaml
grep -c '^  kind: Secret' sealed-key-backup.yaml
helm uninstall sealed-secrets-controller -n p11-11-sealed-ctl --wait | head -2
kubectl -n p11-11-sealed-ctl delete secret -l sealedsecrets.bitnami.com/sealed-secrets-key
kubectl -n p11-11-sealed delete sealedsecret bookstore-db
kubectl -n p11-11-sealed delete pod catalog --wait=false
until_ok 60 "! kubectl -n p11-11-sealed get secret bookstore-db"
kubectl -n p11-11-sealed get sealedsecret,secret 2>&1 | head -3
CMD

echo '## step 17: a fresh controller makes a new key'
run <<CMD
helm install sealed-secrets-controller charts/sealed-secrets-2.22.0.tgz -n p11-11-sealed-ctl \\
  --set-string fullnameOverride=sealed-secrets-controller \\
  --set image.tag='$SEALED_IMG' --wait --timeout 240s | head -2
CMD
echo '## step 18 (deliberate failure): the old SealedSecret does not unseal under the new key'
run <<'CMD'
kubectl apply -f sealed.yaml
sleep 10
kubectl -n p11-11-sealed get secret bookstore-db 2>&1 | head -2
kubectl -n p11-11-sealed get sealedsecret bookstore-db -o jsonpath='{.status.conditions[*].message}{"\n"}' | cut -c1-200
CMD

echo '## step 19: restore the backed-up key, restart the controller; the same SealedSecret now unseals'
run <<'CMD'
kubectl -n p11-11-sealed-ctl delete secret -l sealedsecrets.bitnami.com/sealed-secrets-key
kubectl apply -f sealed-key-backup.yaml
kubectl -n p11-11-sealed-ctl rollout restart deployment/sealed-secrets-controller
kubectl -n p11-11-sealed-ctl rollout status deployment/sealed-secrets-controller --timeout=120s
until_ok 90 "kubectl -n p11-11-sealed get secret bookstore-db"
kubectl -n p11-11-sealed get secret bookstore-db
CMD

# ---------------------------------------------------------------------------
echo '## part 3: Vault (dev mode), the store the next three patterns read'
restricted_ns p11-11-vault >/dev/null
echo '## step 20: install Vault 2.0.4 from the pinned chart; dev mode is the lab-only exception 11.05 explains'
run <<CMD
helm install vault charts/vault-0.34.1.tgz -n p11-11-vault --wait --timeout 300s \\
  --set server.dev.enabled=true --set server.dev.devRootToken=root --set injector.enabled=false \\
  --set server.image.tag='$VAULT_IMG' \\
  --set-json 'server.statefulSet.securityContext.pod={"runAsNonRoot":true,"runAsUser":100,"runAsGroup":1000,"fsGroup":1000,"seccompProfile":{"type":"RuntimeDefault"}}' \\
  --set-json 'server.statefulSet.securityContext.container={"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' | head -2
kubectl -n p11-11-vault wait --for=condition=Ready pod/vault-0 --timeout=240s
CMD

echo '## step 21: Kubernetes auth, two policies and the Bookstore secret'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable kubernetes
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root sh -c 'vault write auth/kubernetes/config kubernetes_host="https://$KUBERNETES_PORT_443_TCP_ADDR:443"' | head -1
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-eso - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
path "secret/data/bookstore/pushed" { capabilities = ["create", "read", "update"] }
path "secret/metadata/bookstore/pushed" { capabilities = ["create", "read", "update"] }
EOF
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-csi - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
EOF
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/kubernetes/role/eso \
  bound_service_account_names=eso-vault bound_service_account_namespaces=p11-11-eso-app policies=bookstore-eso audience=vault ttl=15m | head -1
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/kubernetes/role/csi \
  bound_service_account_names=catalog bound_service_account_namespaces=p11-11-csi-file,p11-11-csi-sync policies=bookstore-csi ttl=15m | head -1
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/db POSTGRES_USER=bookstore POSTGRES_PASSWORD="$SENT" POSTGRES_DB=bookstore | grep -E '^(path|version)'
CMD

echo '## step 22: a default-deny ingress policy on Vault, then one allow for the two namespaces that read from it'
cat >vault-netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-11-vault
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-readers-to-vault
  namespace: p11-11-vault
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: vault
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-11-eso
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-11-csi
      ports:
        - protocol: TCP
          port: 8200
YAML
run <<'CMD'
kubectl apply -f vault-netpol.yaml
CMD

# ---------------------------------------------------------------------------
echo '## part 4: External Secrets Operator, with a Password generator and a PushSecret'
restricted_ns p11-11-eso >/dev/null
restricted_ns p11-11-eso-app >/dev/null
deny_all p11-11-eso-app >/dev/null
echo '## step 23: install ESO 2.12.0 from the verified chart, scoped to the one app namespace'
run <<CMD
helm install external-secrets charts/external-secrets-2.12.0.tgz -n p11-11-eso --set installCRDs=true \\
  --set scopedRBAC=true --set scopedNamespace=p11-11-eso-app \\
  --set image.tag='$ESO_IMG' --set webhook.image.tag='$ESO_IMG' --set certController.image.tag='$ESO_IMG' \\
  --wait --timeout 300s | head -2
podlist p11-11-eso
CMD

cat >eso.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: eso-vault
  namespace: p11-11-eso-app
automountServiceAccountToken: false
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: vault
  namespace: p11-11-eso-app
spec:
  provider:
    vault:
      server: http://vault.p11-11-vault.svc:8200
      path: secret
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: eso
          serviceAccountRef:
            name: eso-vault
            audiences:
              - vault
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bookstore-db
  namespace: p11-11-eso-app
spec:
  refreshInterval: 15s
  secretStoreRef:
    name: vault
    kind: SecretStore
  target:
    name: bookstore-db
    creationPolicy: Owner
  dataFrom:
    - extract:
        key: bookstore/db
YAML
echo '## step 24: a SecretStore, and an ExternalSecret that syncs the Bookstore secret'
run <<'CMD'
for i in 1 2 3 4 5 6; do kubectl apply -f eso.yaml && break; sleep 10; done
kubectl -n p11-11-eso-app wait --for=condition=Ready secretstore/vault externalsecret/bookstore-db --timeout=120s
kubectl -n p11-11-eso-app get secretstore,externalsecret
CMD
consumer p11-11-eso-app catalog '    - name: db
      secret:
        secretName: bookstore-db' > catalog-eso.yaml
run <<'CMD'
kubectl apply -f catalog-eso.yaml && kubectl -n p11-11-eso-app wait --for=condition=Ready pod/catalog --timeout=120s
kubectl -n p11-11-eso-app exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD
CMD

cat >eso-push.yaml <<'YAML'
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  length: 32
  digits: 4
  symbols: 0
  noUpper: false
  allowRepeat: true
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  refreshInterval: 1h
  target:
    name: bookstore-session
  dataFrom:
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: Password
          name: bookstore-session
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  refreshInterval: 1h
  updatePolicy: Replace
  deletionPolicy: Delete
  secretStoreRefs:
    - name: vault
      kind: SecretStore
  selector:
    secret:
      name: bookstore-session
  data:
    - match:
        secretKey: password
        remoteRef:
          remoteKey: bookstore/pushed
          property: session-key
YAML
echo '## step 25: a generator makes a value in the cluster, and a PushSecret writes it into Vault'
run <<'CMD'
kubectl apply -f eso-push.yaml
kubectl -n p11-11-eso-app wait --for=condition=Ready externalsecret/bookstore-session pushsecret/bookstore-session --timeout=120s
kubectl -n p11-11-eso-app get secret bookstore-session -o jsonpath='{.data.password}' | base64 -d | wc -c | tr -d ' '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get -field=session-key secret/bookstore/pushed | wc -c | tr -d ' '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv metadata get secret/bookstore/pushed | grep -E '^current_version'
CMD

echo '## step 25b (deliberate failure): delete the PushSecret; with deletionPolicy Delete it cannot finish, because the Vault policy does not allow delete'
run <<'CMD'
kubectl -n p11-11-eso-app delete pushsecret bookstore-session --wait=false
sleep 20
kubectl -n p11-11-eso-app get pushsecret bookstore-session --no-headers | awk '{print $1, $NF}'
[ -n "$(kubectl -n p11-11-eso-app get pushsecret bookstore-session -o jsonpath='{.metadata.deletionTimestamp}')" ] && echo 'deletionTimestamp is set, the object is still there'
kubectl -n p11-11-eso-app get pushsecret bookstore-session -o jsonpath='{.status.conditions[*].reason}{"\n"}{.status.conditions[*].message}{"\n"}' 2>&1 | cut -c1-240
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get -field=session-key secret/bookstore/pushed | wc -c | tr -d ' '
CMD
echo '## step 25c: add delete to the policy; the PushSecret finishes and the value leaves Vault'
run <<'CMD'
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-eso - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
path "secret/data/bookstore/pushed" { capabilities = ["create", "read", "update", "delete"] }
path "secret/metadata/bookstore/pushed" { capabilities = ["create", "read", "update", "delete"] }
EOF
kubectl -n p11-11-eso-app wait --for=delete pushsecret/bookstore-session --timeout=150s
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get secret/bookstore/pushed 2>&1 | grep -E 'No value|deletion_time|version|Code' | head -3
CMD

# ---------------------------------------------------------------------------
echo '## part 5: the Secrets Store CSI driver with the Vault provider'
cat >csi-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p11-11-csi
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
restricted_ns p11-11-csi-file >/dev/null
restricted_ns p11-11-csi-sync >/dev/null
deny_all p11-11-csi-file >/dev/null
deny_all p11-11-csi-sync >/dev/null
echo '## step 26: the driver namespace is the one exception: privileged, because the node plugin mounts host paths'
run <<'CMD'
kubectl apply -f csi-ns.yaml
kubectl get ns p11-11-csi -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/warn
CMD

echo '## step 27: install the driver with sync and rotation on, then the Vault provider'
run <<CMD
helm install csi-driver charts/secrets-store-csi-driver-1.6.2.tgz -n p11-11-csi \\
  --set linux.image.tag='$CSI_DRIVER_IMG' --set linux.crds.image.tag='$CSI_CRDS_IMG' \\
  --set linux.registrarImage.tag='$CSI_REG_IMG' --set linux.livenessProbeImage.tag='$CSI_LIVE_IMG' \\
  --set syncSecret.enabled=true --set enableSecretRotation=true --set rotationPollInterval=15s \\
  --wait --timeout 300s | head -2
CMD
run <<CMD
helm install vault-csi charts/vault-0.34.1.tgz -n p11-11-csi \\
  --set server.enabled=false --set server.authDelegator.enabled=false --set injector.enabled=false \\
  --set csi.enabled=true --set global.externalVaultAddr=http://vault.p11-11-vault.svc:8200 \\
  --set csi.image.tag='$VAULT_CSI_IMG' --set csi.agent.image.tag='$VAULT_IMG' \\
  --set-json 'csi.daemonSet.securityContext.pod={"seccompProfile":{"type":"RuntimeDefault"}}' \\
  --set-json 'csi.daemonSet.securityContext.container={"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \\
  --wait --timeout 300s | head -2
kubectl -n p11-11-csi rollout status daemonset/csi-driver-secrets-store-csi-driver --timeout=180s
kubectl -n p11-11-csi rollout status daemonset/vault-csi-csi-provider --timeout=180s
podlist p11-11-csi
CMD

cat >csi-file.yaml <<'YAML'
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: vault-bookstore-db
  namespace: p11-11-csi-file
spec:
  provider: vault
  parameters:
    roleName: csi
    vaultAddress: http://vault.p11-11-vault.svc:8200
    objects: |
      - objectName: POSTGRES_PASSWORD
        secretPath: secret/data/bookstore/db
        secretKey: POSTGRES_PASSWORD
YAML
cat >csi-sync.yaml <<'YAML'
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: vault-bookstore-db
  namespace: p11-11-csi-sync
spec:
  provider: vault
  parameters:
    roleName: csi
    vaultAddress: http://vault.p11-11-vault.svc:8200
    objects: |
      - objectName: POSTGRES_PASSWORD
        secretPath: secret/data/bookstore/db
        secretKey: POSTGRES_PASSWORD
  secretObjects:
    - secretName: bookstore-db
      type: Opaque
      data:
        - objectName: POSTGRES_PASSWORD
          key: POSTGRES_PASSWORD
YAML
CSIVOL='    - name: db
      csi:
        driver: secrets-store.csi.k8s.io
        readOnly: true
        volumeAttributes:
          secretProviderClass: vault-bookstore-db'
consumer p11-11-csi-file catalog "$CSIVOL" > catalog-csi-file.yaml
consumer p11-11-csi-sync catalog "$CSIVOL" '        - name: POSTGRES_PASSWORD_AT_START
          valueFrom:
            secretKeyRef:
              name: bookstore-db
              key: POSTGRES_PASSWORD
' > catalog-csi-sync.yaml

echo '## step 28: mount the secret as a file; no Secret object is created'
run <<'CMD'
kubectl apply -f csi-file.yaml -f catalog-csi-file.yaml
kubectl -n p11-11-csi-file wait --for=condition=Ready pod/catalog --timeout=180s
kubectl -n p11-11-csi-file exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD; echo
kubectl -n p11-11-csi-file get secret -o name 2>/dev/null | wc -l | tr -d ' '
CMD

echo '## step 29: with secretObjects, the Kubernetes Secret exists only once a Pod mounts the volume'
run <<'CMD'
kubectl apply -f csi-sync.yaml
kubectl -n p11-11-csi-sync get secret bookstore-db 2>&1 | head -2
kubectl apply -f catalog-csi-sync.yaml
kubectl -n p11-11-csi-sync wait --for=condition=Ready pod/catalog --timeout=180s
kubectl -n p11-11-csi-sync get secret bookstore-db
kubectl -n p11-11-csi-sync exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD; echo
CMD

# ---------------------------------------------------------------------------
echo '## part 6: which pattern leaves material in etcd'
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name 2>/dev/null | head -1)
ETCD=${ETCD#pod/}
etcdq() { kubectl -n kube-system exec "$ETCD" -c etcd -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key "$@"; }
etcd_row() { # label prefix
  local keys hits
  keys=$(etcdq get "$2" --prefix --keys-only 2>/dev/null | grep -c '^/registry')
  hits=$(etcdq get "$2" --prefix --print-value-only 2>/dev/null | grep -a -c "$SENT")
  printf '%-28s keys=%s  lines-holding-the-password=%s\n' "$1" "$keys" "$hits"
}
echo '## step 30: read etcd directly, one prefix per pattern'
run <<'CMD'
etcd_row 'SOPS: Secret' /registry/secrets/p11-11-sops/
etcd_row 'Sealed: SealedSecret' /registry/bitnami.com/sealedsecrets/p11-11-sealed/
etcd_row 'Sealed: Secret' /registry/secrets/p11-11-sealed/
etcd_row 'ESO: Secret' /registry/secrets/p11-11-eso-app/
etcd_row 'CSI, file only: Secret' /registry/secrets/p11-11-csi-file/
etcd_row 'CSI, synced: Secret' /registry/secrets/p11-11-csi-sync/
CMD

echo '## step 30b: client-side apply also wrote the value into the last-applied annotation; server-side apply does not'
run <<'CMD'
kubectl -n p11-11-sops delete secret bookstore-db
(cd sops && kustomize build --enable-alpha-plugins --enable-exec . | kubectl apply --server-side -f -)
etcd_row 'SOPS, server-side apply' /registry/secrets/p11-11-sops/
CMD

echo '## step 31: the synced Secret goes when the last Pod that mounts it goes'
run <<'CMD'
kubectl -n p11-11-csi-sync delete pod catalog --wait=true --timeout=90s
until_ok 60 "! kubectl -n p11-11-csi-sync get secret bookstore-db"
kubectl -n p11-11-csi-sync get secret bookstore-db 2>&1 | head -2
etcd_row 'CSI, synced: Secret' /registry/secrets/p11-11-csi-sync/
CMD
kubectl apply -f catalog-csi-sync.yaml >/dev/null 2>&1
kubectl -n p11-11-csi-sync wait --for=condition=Ready pod/catalog --timeout=180s >/dev/null 2>&1

echo '## step 32: rotate the value in Vault; three consumers follow, timed from the change'
run <<'CMD'
t0=$(date +%s)
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/db POSTGRES_USER=bookstore POSTGRES_PASSWORD="$NEWPW" POSTGRES_DB=bookstore | grep -E '^version'
(until_ok 300 "kubectl -n p11-11-eso-app get secret bookstore-db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d | grep -q $NEWPW" && echo "ESO: the synced Secret changed within $(( $(date +%s) - t0 )) seconds (refreshInterval 15s)") &
(until_ok 300 "kubectl -n p11-11-eso-app exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD | grep -q $NEWPW" && echo "ESO: the file in the Pod that mounts that Secret changed within $(( $(date +%s) - t0 )) seconds") &
(until_ok 300 "kubectl -n p11-11-csi-sync exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD | grep -q $NEWPW" && echo "CSI: the mounted file changed within $(( $(date +%s) - t0 )) seconds (rotationPollInterval 15s)") &
wait
echo "CSI Secret now: $(kubectl -n p11-11-csi-sync get secret bookstore-db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)"
echo "CSI Pod env, read at its start: $(kubectl -n p11-11-csi-sync exec catalog -- sh -c 'echo $POSTGRES_PASSWORD_AT_START')"
CMD

# ---------------------------------------------------------------------------
echo '## part 7: Vault Transit, a key that never leaves Vault'
PT=$(printf '%s' "$SENT" | base64 | tr -d '\n')
echo '## step 33: enable Transit, create a key, encrypt'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault secrets enable transit
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -f transit/keys/bookstore-db >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(name|type|latest_version|min_decryption_version) '
ct1=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "ciphertext prefix: ${ct1%%:*}:$(echo "$ct1" | cut -d: -f2): length ${#ct1}"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" | base64 -d; echo
CMD

echo '## step 34: rotate the key; new ciphertext uses version 2, old ciphertext still decrypts'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -f transit/keys/bookstore-db/rotate >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(latest_version|min_decryption_version) '
ct2=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "new ciphertext prefix: $(echo "$ct2" | cut -d: -f1-2)"
echo "old ciphertext prefix: $(echo "$ct1" | cut -d: -f1-2)"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" | base64 -d; echo
CMD

echo '## step 35: rewrap with a token that may rewrap but not decrypt'
run <<'CMD'
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write transit-rewrap-only - <<'EOF'
path "transit/rewrap/bookstore-db" { capabilities = ["update"] }
EOF
rw=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault token create -policy=transit-rewrap-only -ttl=10m -field=token)
ct1b=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$rw vault write -field=ciphertext transit/rewrap/bookstore-db ciphertext="$ct1")
echo "rewrapped prefix: $(echo "$ct1b" | cut -d: -f1-2)"
CMD
echo '## step 36 (deliberate failure): the same token tries to decrypt'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$rw vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1b" 2>&1 | grep -E 'Code|permission denied' | head -2
CMD

echo '## step 37: retire version 1; the old ciphertext is refused, the rewrapped one is not'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write transit/keys/bookstore-db/config min_decryption_version=2 >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(latest_version|min_decryption_version) '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1b" | base64 -d; echo
CMD
echo '## step 38 (deliberate failure): decrypt the ciphertext that was never rewrapped'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" 2>&1 | grep -E 'Code|ciphertext' | head -2 | cut -c1-200
CMD

echo '## step 39: envelope encryption. Transit hands out a data key (DEK) and the same key wrapped by the Transit key (KEK)'
printf 'orders export: three rows\n' > export.txt
run <<'CMD'
out=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -format=json -f transit/datakey/plaintext/bookstore-db)
export DEK=$(echo "$out" | sed -n 's/.*"plaintext": "\([^"]*\)".*/\1/p')
wrapped=$(echo "$out" | sed -n 's/.*"ciphertext": "\([^"]*\)".*/\1/p')
echo "wrapped DEK prefix: $(echo "$wrapped" | cut -d: -f1-2); DEK is $(echo "$DEK" | base64 -d | wc -c | tr -d ' ') bytes"
openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:DEK -in export.txt -out export.enc
unset DEK out
echo "data file: $(wc -c < export.enc | tr -d ' ') bytes; the DEK is gone from this shell, only the wrapped DEK is kept"
export DEK=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$wrapped")
openssl enc -d -aes-256-cbc -pbkdf2 -pass env:DEK -in export.enc
unset DEK
CMD

# ---------------------------------------------------------------------------
echo '## part 8: Vault JWT auth with the claims a GitHub Actions job presents'
openssl genrsa -out jwt.key 2048 >/dev/null 2>&1
openssl rsa -in jwt.key -pubout -out jwt.pub >/dev/null 2>&1
b64u() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
mkjwt() { # claims-json
  local h p s
  h=$(printf '{"alg":"RS256","typ":"JWT"}' | b64u)
  p=$(printf '%s' "$1" | b64u)
  s=$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign jwt.key | b64u)
  printf '%s.%s.%s' "$h" "$p" "$s"
}
now=$(date +%s); exp=$((now + 300))
WF='example-org/bookstore/.github/workflows/deploy.yml@refs/heads/main'
claims_for() { # repository ref audience
  printf '{"iss":"https://token.actions.githubusercontent.com","aud":"%s","sub":"repo:%s:ref:%s","repository":"%s","repository_owner":"example-org","ref":"%s","job_workflow_ref":"%s","iat":%s,"nbf":%s,"exp":%s}' \
    "$3" "$1" "$2" "$1" "$2" "$WF" "$now" "$now" "$exp"
}

echo '## step 40: a jwt auth mount that trusts one issuer key, and a role bound to one repository, one branch and one workflow'
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable -path=jwt-lab jwt
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-lab/config jwt_validation_pubkeys="$(cat jwt.pub)" bound_issuer=https://token.actions.githubusercontent.com | head -1
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write ci-read - <<'EOF'
path "secret/data/bookstore/ci" { capabilities = ["read"] }
EOF
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-lab/role/ci-deploy - <<'JSON'
{
  "role_type": "jwt",
  "user_claim": "repository",
  "bound_audiences": ["vault-lab"],
  "bound_claims": {
    "repository": "example-org/bookstore",
    "ref": "refs/heads/main",
    "job_workflow_ref": "example-org/bookstore/.github/workflows/deploy.yml@refs/heads/main"
  },
  "token_policies": ["ci-read"],
  "token_ttl": "5m",
  "token_max_ttl": "10m"
}
JSON
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/ci registry_token=lab-ci-value | grep '^version'
CMD

echo '## step 41: a job on main in the right repository logs in and reads one secret'
run <<'CMD'
echo "$(claims_for example-org/bookstore refs/heads/main vault-lab)"
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main vault-lab)")
tok=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt")
echo "token issued: ${tok%%.*}.<redacted>"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$tok vault kv get -field=registry_token secret/bookstore/ci; echo
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$tok vault kv get secret/bookstore/db 2>&1 | grep -E 'Code|permission denied' | head -2
CMD

echo '## step 42 (deliberate failure): a job from another repository, then a job on a feature branch'
run <<'CMD'
jwt=$(mkjwt "$(claims_for example-org/other refs/heads/main vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|claim' | head -2 | cut -c1-200
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/feature vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|claim' | head -2 | cut -c1-200
CMD

echo '## step 43 (deliberate failure): the right claims in a token for the wrong audience'
run <<'CMD'
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main someone-else)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|audience' | head -2 | cut -c1-200
CMD

echo "## step 44: a second mount that discovers GitHub's real signing keys; the lab's token is not signed by them"
run <<'CMD'
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable -path=jwt-github jwt
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-github/config oidc_discovery_url=https://token.actions.githubusercontent.com bound_issuer=https://token.actions.githubusercontent.com 2>&1 | head -2 | cut -c1-200
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-github/role/ci-deploy - <<'JSON' | head -1
{ "role_type": "jwt", "user_claim": "repository", "bound_audiences": ["vault-lab"], "bound_claims": { "repository": "example-org/bookstore" }, "token_policies": ["ci-read"], "token_ttl": "5m" }
JSON
CMD
echo '## step 45 (deliberate failure): a token the lab signed, offered to the mount that trusts GitHub'
run <<'CMD'
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-github/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|signature|verif|key' | head -2 | cut -c1-200
CMD

# ---------------------------------------------------------------------------
echo '## part 9: OpenBao, the same Transit calls against the MPL-2.0 fork'
restricted_ns p11-11-bao >/dev/null
deny_all p11-11-bao >/dev/null
cat >bao.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: openbao
  namespace: p11-11-bao
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: openbao
  namespace: p11-11-bao
  labels:
    app.kubernetes.io/name: openbao
spec:
  serviceAccountName: openbao
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: openbao
      image: $BAO_IMG
      args: ["server", "-dev", "-dev-root-token-id=root", "-dev-listen-address=0.0.0.0:8200"]
      env:
        - name: HOME
          value: /tmp
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 50m
          memory: 128Mi
        limits:
          memory: 256Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
echo '## step 46: run OpenBao 2.7.3 in dev mode and ask both servers for their version'
run <<'CMD'
kubectl apply -f bao.yaml
kubectl -n p11-11-bao wait --for=condition=Ready pod/openbao --timeout=180s
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault version
kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao version
CMD

echo '## step 47: the Transit steps, unchanged, against OpenBao'
run <<'CMD'
B="kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao"
$B secrets enable transit
$B write -f transit/keys/bookstore-db >/dev/null
$B read transit/keys/bookstore-db | grep -E '^(name|type|latest_version) '
bct=$($B write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "OpenBao ciphertext prefix: $(echo "$bct" | cut -d: -f1-2)"
$B write -f transit/keys/bookstore-db/rotate >/dev/null
$B read transit/keys/bookstore-db | grep -E '^latest_version '
$B write -field=ciphertext transit/rewrap/bookstore-db ciphertext="$bct" | cut -d: -f1-2
$B write -field=plaintext transit/decrypt/bookstore-db ciphertext="$bct" | base64 -d; echo
CMD

echo '## step 48: the token formats differ (Vault hvs., OpenBao s.), which breaks a client that parses them'
run <<'CMD'
vt=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault token create -policy=default -ttl=5m -field=token)
bt=$(kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao token create -policy=default -ttl=5m -field=token)
echo "Vault token starts with ${vt%%.*}., OpenBao token starts with ${bt%%.*}."
CMD

echo '## cleanup follows when the script exits'
