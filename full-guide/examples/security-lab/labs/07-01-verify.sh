#!/usr/bin/env bash
# Lab 07.01, verify steps: check a third-party chart, read its render, scan it,
# mirror it into a local OCI registry and pin it by digest. No cluster is
# needed, and the script never calls kubectl, so it cannot touch one.
#
# Run this from any directory. Its output is appended to the chapter's
# transcript as steps 2d to 2n. It creates one scratch directory and one
# registry container named p07-01-registry (the registry image is pinned by
# digest; it is read-only, has no capabilities and no way to gain privilege,
# and listens on 127.0.0.1:5001 only). It deletes both at the end. Every
# namespace name below, for example p07-01-cert-manager, is only a string that
# Helm writes into a render: nothing is applied anywhere.
#
# The flow, for one chart you did not write (cert-manager, which signs its
# chart and its images):
#   2d  the tools, by pinned release and published SHA-256
#   2e  the chapter's Argo CD chart, checked with the provenance file the
#       chapter's cosign check could not see
#   2f  a popular chart that publishes no signature at all
#   2g  cert-manager: helm pull --verify, then a deliberate tamper
#   2h  cert-manager: the cosign signatures on the chart and its images
#   2i  render the chart and read what it creates
#   2j  scan the render
#   2k  mirror the chart into a registry the lab runs
#   2l  pin the mirrored chart and its images by digest
#   2m  a deliberate retag of the mirror, and what still holds
#   2n  clean up
#
# Needs on the host: Linux x86_64 (or macOS arm64 for a dry run), Helm v3.22.1,
# curl, jq, gpg and Docker. Set LAB_REGISTRY_RUNNING=1 to use a registry you
# already run at localhost:5001 instead of starting one (it is then left alone).
# Without that variable the script exits 2 before it downloads anything if
# something already answers at localhost:5001.
set +e

# ---------------------------------------------------------------------------
# Pins. Each SHA-256 was read from the release's own published checksum file
# and is compared with that file again at run time.
COSIGN_V=v3.1.4
TRIVY_V=0.76.1
YQ_V=v4.54.3
ORAS_V=1.4.0
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    COSIGN_FILE=cosign-linux-amd64
    COSIGN_SHA=424e2c97d0b45fd7a6b608a87f090f35633f4c23ece5f092d48bba11aaf4bbfa
    TRIVY_FILE=trivy_${TRIVY_V}_Linux-64bit.tar.gz
    TRIVY_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
    YQ_FILE=yq_linux_amd64
    YQ_SHA=129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
    ORAS_FILE=oras_${ORAS_V}_linux_amd64.tar.gz
    ORAS_SHA=d8e1dce2fd8ce996f1d901845b688eb0cf505a6082897606f053825bb47935d1 ;;
  Darwin-arm64)
    COSIGN_FILE=cosign-darwin-arm64
    COSIGN_SHA=9f9b8cd557cf2e5b3df3373a00baa005a86b02391e3e06dd0ce37b3a1533d3a4
    TRIVY_FILE=trivy_${TRIVY_V}_macOS-ARM64.tar.gz
    TRIVY_SHA=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5
    YQ_FILE=yq_darwin_arm64
    YQ_SHA=a2aebb93b5bdcb61bb76f630e42a0ef6a3ee10842a6516cd7b9e4080786ec593
    ORAS_FILE=oras_${ORAS_V}_darwin_arm64.tar.gz
    ORAS_SHA=0a7f499bb28793a97bd0939de8654607e753ff6082fd72697a700868b9cdab53 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m): the pins cover linux-x86_64 and darwin-arm64" >&2; exit 2 ;;
esac

# The chart under review, by the version and the digest the review recorded.
CM_REF=quay.io/jetstack/charts/cert-manager
CM_VERSION=v1.21.3
CM_DIGEST=sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
# What cert-manager publishes for verification (its code-signing page): the
# Helm keyring named by the signing key's fingerprint, and the cosign key.
# Neither file has a published hash; the hashes here are the ones the review
# recorded when it first fetched them.
CM_KEYRING_FPR=1020CF3C033D4F35BAE1C19E1226061C665DF13E
CM_KEYRING_URL=https://cert-manager.io/public-keys/cert-manager-keyring-2021-09-20-${CM_KEYRING_FPR}.gpg
CM_KEYRING_SHA=3c150100c94f127dc92acbc5d71dc6417cd87b726fc542ea5e15e8f98653284c
CM_COSIGN_KEY_URL=https://cert-manager.io/public-keys/cert-manager-pubkey-2021-09-20.pem
CM_COSIGN_KEY_SHA=62151ffda7bb5350367480750ff1cb75d53f0f83baca524044e5274aa83b63a6
# The Argo CD chart that the chapter pins, and the key fingerprint that the
# argo-helm README gives for its chart provenance.
ARGO_REF=ghcr.io/argoproj/argo-helm/argo-cd
ARGO_VERSION=10.11.6
ARGO_KEY_URL=https://argoproj.github.io/argo-helm/pgp_keys.asc
ARGO_FPR=2B8F22F57260EFA67BE1C5824B11F800CD9D2252
# A popular chart whose publisher signs nothing (checked on the day of the run).
GRAFANA_REF=ghcr.io/grafana/helm-charts/grafana
GRAFANA_VERSION=10.5.15
# The registry the lab runs (its image, pinned by digest, is the one lab 05.03 pins).
REG_NAME=p07-01-registry
REG_ADDR=localhost:5001
NS=p07-01-cert-manager

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
command -v sha256sum >/dev/null 2>&1 || sha256sum() { shasum -a 256 "$@"; }

for t in curl jq gpg helm; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on the PATH" >&2; exit 2; }
done
if [ "${LAB_REGISTRY_RUNNING:-0}" != 1 ]; then
  command -v docker >/dev/null 2>&1 || { echo "needs docker (or LAB_REGISTRY_RUNNING=1)" >&2; exit 2; }
fi
case "$(helm version --short 2>/dev/null)" in
  v3.22.1+*) ;;
  *) echo "needs Helm v3.22.1, the chapter's pin: $(helm version --short 2>&1)" >&2; exit 2 ;;
esac

# Refuse to start when something already answers on the registry port. The wait
# loop in step 2k would succeed against any registry there, and the lab would
# then copy charts into, and push a tampered chart over, a registry that is
# not the lab's own. A leftover container of this lab's own name is removed
# first, so a rerun after a crash is not refused.
if [ "${LAB_REGISTRY_RUNNING:-0}" != 1 ]; then
  docker rm -f "$REG_NAME" >/dev/null 2>&1
  if curl -s -o /dev/null -m 3 "http://$REG_ADDR/v2/"; then
    echo "something already answers on $REG_ADDR, so the lab will not start its registry there." >&2
    echo "Stop it, or set LAB_REGISTRY_RUNNING=1 to use it (it is then left alone)." >&2
    exit 2
  fi
fi

work=$(mktemp -d) && cd "$work" || exit 2
mkdir bin review
export PATH="$work/bin:$PATH"
# Keep Helm's cache and gpg's home out of the host's own, so no earlier pull
# changes what this run sees.
export HELM_CACHE_HOME="$work/helm-cache" HELM_CONFIG_HOME="$work/helm-config" HELM_DATA_HOME="$work/helm-data"
export GNUPGHOME="$work/gnupg"; mkdir -m 700 "$GNUPGHOME"
gpg --list-keys >/dev/null 2>&1   # creates the keyring files now, so gpg is quiet later
export REG_ADDR NS CM_REF CM_VERSION CM_DIGEST CM_KEYRING_FPR ARGO_REF ARGO_VERSION ARGO_FPR \
  GRAFANA_REF GRAFANA_VERSION
cleanup() {
  if [ "${LAB_REGISTRY_RUNNING:-0}" != 1 ]; then docker rm -f "$REG_NAME" >/dev/null 2>&1; fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# fetch FILE URL PINNED PUBLISHED: download, then accept only a file whose
# SHA-256 equals both the pin and the value the release publishes.
fetch() {
  local got
  curl -fsSL --retry 3 -o "$1" "$2" || { echo "download failed: $2"; return 1; }
  got=$(sha256sum "$1" | cut -d' ' -f1)
  if [ "$got" = "$3" ] && [ "$got" = "$4" ]; then echo "sha256 ok: $1  $got"; return 0; fi
  echo "sha256 MISMATCH: $1  pinned $3  published $4  got $got  (refusing to use it)"; return 1
}

echo '## step 2d: the tools, by pinned release and published SHA-256'
{
  base=https://github.com/sigstore/cosign/releases/download/$COSIGN_V
  pub=$(curl -fsSL "$base/cosign_checksums.txt" | awk -v n="$COSIGN_FILE" '$2==n {print $1}')
  fetch cosign "$base/$COSIGN_FILE" "$COSIGN_SHA" "$pub" && install -m 0755 cosign bin/cosign
  base=https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V
  pub=$(curl -fsSL "$base/trivy_${TRIVY_V}_checksums.txt" | awk -v n="$TRIVY_FILE" '$2==n {print $1}')
  fetch trivy.tgz "$base/$TRIVY_FILE" "$TRIVY_SHA" "$pub" && tar -xzf trivy.tgz -C bin trivy
  base=https://github.com/mikefarah/yq/releases/download/$YQ_V
  pub=$(curl -fsSL "$base/checksums" | awk -v n="$YQ_FILE" '$1==n {print $19}')
  fetch yq "$base/$YQ_FILE" "$YQ_SHA" "$pub" && install -m 0755 yq bin/yq
  base=https://github.com/oras-project/oras/releases/download/v$ORAS_V
  pub=$(curl -fsSL "$base/oras_${ORAS_V}_checksums.txt" | awk -v n="$ORAS_FILE" '$2==n {print $1}')
  fetch oras.tgz "$base/$ORAS_FILE" "$ORAS_SHA" "$pub" && tar -xzf oras.tgz -C bin oras
  echo
} 2>&1
for t in cosign trivy yq oras; do
  [ -x "bin/$t" ] || { echo "tool $t is missing, so the lab cannot continue"; exit 2; }
done
run <<'CMD'
helm version --short
cosign version | grep GitVersion
trivy --version | head -n 1
yq --version
oras version | head -n 1
CMD

# ---------------------------------------------------------------------------
echo '## step 2e: the chapter'"'"'s Argo CD chart, checked with the route cosign cannot see'
run <<'CMD'
curl -fsSL -o argo-pgp-keys.asc "$ARGO_KEY_URL" && gpg --dearmor < argo-pgp-keys.asc > argo.gpg
got=$(gpg --show-keys --with-colons argo.gpg | awk -F: '$1=="fpr" {print $10; exit}')
echo "key fingerprint: $got"
[ "$got" = "$ARGO_FPR" ] && echo "matches the fingerprint in the argo-helm README" || echo "DOES NOT MATCH the README"
CMD
# Silent gate: the run block prints the comparison but goes on. No chart is
# verified against a keyring whose fingerprint is not the published one.
[ "$(gpg --show-keys --with-colons argo.gpg 2>/dev/null | awk -F: '$1=="fpr" {print $10; exit}')" = "$ARGO_FPR" ] \
  || { rm -f argo-pgp-keys.asc argo.gpg; echo "the Argo CD key is not the fingerprint the argo-helm README lists; stopping" >&2; exit 1; }
run <<'CMD'
mkdir argo && helm pull oci://$ARGO_REF --version $ARGO_VERSION --verify --keyring argo.gpg -d argo | sed 's/ <[^>]*>//'
CMD

# ---------------------------------------------------------------------------
echo '## step 2f: a popular chart whose publisher signs nothing'
run <<'CMD'
mkdir grafana && helm pull oci://$GRAFANA_REF --version $GRAFANA_VERSION --verify --keyring argo.gpg -d grafana
CMD
run <<'CMD'
cosign tree $GRAFANA_REF:$GRAFANA_VERSION
CMD

# ---------------------------------------------------------------------------
echo '## step 2g: cert-manager, helm pull --verify against the keyring it publishes'
run <<'CMD'
curl -fsSL -o cm.gpg "$CM_KEYRING_URL" && curl -fsSL -o cm.pem "$CM_COSIGN_KEY_URL"
echo "$CM_KEYRING_SHA  cm.gpg" | sha256sum -c -
echo "$CM_COSIGN_KEY_SHA  cm.pem" | sha256sum -c -
got=$(gpg --show-keys --with-colons cm.gpg | awk -F: '$1=="fpr" {print $10; exit}')
[ "$got" = "$CM_KEYRING_FPR" ] && echo "keyring fingerprint $got matches the one in the file name on the code-signing page"
CMD
# Silent gate: both files must be the pinned ones, and the keyring must carry
# the fingerprint the code-signing page names, before anything is verified with them.
{ echo "$CM_KEYRING_SHA  cm.gpg" | sha256sum -c - \
  && echo "$CM_COSIGN_KEY_SHA  cm.pem" | sha256sum -c - \
  && [ "$(gpg --show-keys --with-colons cm.gpg | awk -F: '$1=="fpr" {print $10; exit}')" = "$CM_KEYRING_FPR" ]; } >/dev/null 2>&1 \
  || { rm -f cm.gpg cm.pem; echo "the cert-manager keyring or cosign key is not the pinned one; stopping" >&2; exit 1; }
run <<'CMD'
mkdir cm && helm pull oci://$CM_REF --version $CM_VERSION --verify --keyring cm.gpg -d cm | sed 's/ <[^>]*>//'
ls cm
CMD
run <<'CMD'
verified=$(helm pull oci://$CM_REF --version $CM_VERSION --verify --keyring cm.gpg -d cm 2>&1 | awk '/^Chart Hash Verified/ {print $4}')
tag_digest=$(helm pull oci://$CM_REF --version $CM_VERSION -d cm 2>&1 | awk '/^Digest:/ {print $2; exit}')
echo "hash the signature covers: $verified"
echo "digest the tag serves now: $tag_digest"
[ "$tag_digest" = "$CM_DIGEST" ] && echo "the tag still serves the digest this review recorded"
CMD
run <<'CMD'
helm verify --keyring cm.gpg cm/cert-manager-$CM_VERSION.tgz | sed 's/ <[^>]*>//'
CMD
echo '# deliberate action: change one value in a copy of the chart, repack it, and check it against the original provenance'
run <<'CMD'
mkdir -p tamper/src tamper/out && tar -xzf cm/cert-manager-$CM_VERSION.tgz -C tamper/src
sed 's#^imageRegistry: .*#imageRegistry: registry.invalid#' tamper/src/cert-manager/values.yaml > tamper/values.new && mv tamper/values.new tamper/src/cert-manager/values.yaml
helm package tamper/src/cert-manager -d tamper/out | sed 's#saved it to: .*/#saved it to: <tmp>/#'
cp cm/cert-manager-$CM_VERSION.tgz.prov tamper/out/
helm verify --keyring cm.gpg tamper/out/cert-manager-$CM_VERSION.tgz
CMD

# ---------------------------------------------------------------------------
echo '## step 2h: the cosign signatures on the chart and on the five images it names'
run <<'CMD'
V="cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --key cm.pem"
echo "chart  $($V $CM_REF@$CM_DIGEST 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"')"
: > image-digests.txt
for img in cert-manager-controller cert-manager-webhook cert-manager-cainjector cert-manager-acmesolver cert-manager-startupapicheck; do
  d=$($V quay.io/jetstack/$img:$CM_VERSION 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"')
  echo "$img $d" | tee -a image-digests.txt
done
CMD
run <<'CMD'
cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity-regexp 'https://github.com/cert-manager/.*' $CM_REF@$CM_DIGEST
CMD

# ---------------------------------------------------------------------------
echo '## step 2i: render the chart and read what it creates'
run <<'CMD'
helm template cert-manager cm/cert-manager-$CM_VERSION.tgz -n $NS --set crds.enabled=true > review/cert-manager.yaml
yq -o=json -I=0 '.' review/cert-manager.yaml > cert-manager.json
jq -r 'select(.kind) | .kind' cert-manager.json | sort | uniq -c | sort -rn
CMD
run <<'CMD'
jq -r 'select(.kind) | if .metadata.namespace then "namespaced" else "cluster-scoped" end' cert-manager.json | sort | uniq -c
jq -r 'select(.kind and (.metadata.namespace | not)) | .kind' cert-manager.json | sort -u | paste -sd' ' -
CMD
run <<'CMD'
jq -r --arg ns "$NS" 'select(.metadata.namespace != null and .metadata.namespace != $ns) | .kind + " " + .metadata.name + " in " + .metadata.namespace' cert-manager.json
CMD
run <<'CMD'
jq -r 'select(.kind == "ClusterRole") | select(any(.rules[]; (.resources // []) | index("secrets"))) | .metadata.name + ": " + ([.rules[] | select((.resources // []) | index("secrets")) | .verbs | join(",")] | join(" | "))' cert-manager.json
jq -s '[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[] | select(((.verbs // []) | index("*")) or ((.resources // []) | index("*")))] | length' cert-manager.json
CMD
run <<'CMD'
jq -r 'select(.kind | test("WebhookConfiguration")) | [.kind, .metadata.name, (.webhooks | length | tostring) + " webhook(s)", "failurePolicy=" + .webhooks[0].failurePolicy] | join(" ")' cert-manager.json
jq -r 'select(.metadata.annotations["helm.sh/hook"]) | [.kind, .metadata.name, .metadata.annotations["helm.sh/hook"]] | join(" ")' cert-manager.json
CMD
run <<'CMD'
grep -oE 'quay\.io/[^" ]+' review/cert-manager.yaml | sort | uniq -c
grep -c '@sha256:' review/cert-manager.yaml
CMD
run <<'CMD'
jq -r 'select(.kind == "Deployment") | .metadata.name as $n | .spec.template.spec as $p | $p.containers[] | [$n, "runAsNonRoot=" + ($p.securityContext.runAsNonRoot | tostring), "seccomp=" + ($p.securityContext.seccompProfile.type // "none"), "allowPrivilegeEscalation=" + (.securityContext.allowPrivilegeEscalation | tostring), "readOnlyRootFilesystem=" + (.securityContext.readOnlyRootFilesystem | tostring), "drop=" + ((.securityContext.capabilities.drop // []) | join(",")), "resources=" + (if (.resources // {}) == {} then "none" else "set" end)] | join(" ")' cert-manager.json
CMD

# ---------------------------------------------------------------------------
echo '## step 2j: scan the render'
run <<'CMD'
trivy config --quiet --severity HIGH,CRITICAL review | grep -E "Tests:|Failures:"
CMD
run <<'CMD'
trivy config --quiet --severity HIGH,CRITICAL --format json review | jq -r '.Results[]?.Misconfigurations[]? | .ID + " " + .Severity + " " + .Title' | sort | uniq -c
CMD
run <<'CMD'
trivy config --quiet --include-non-failures --format json review | jq -r '[.Results[]?.Misconfigurations[]? | select(.ID | IN("KSV-0012","KSV-0014","KSV-0001","KSV-0003","KSV-0030"))] | group_by(.ID) | map(.[0].ID + " " + (map(.Status) | group_by(.) | map(.[0] + "=" + (length | tostring)) | join(" "))) | .[]'
CMD

# ---------------------------------------------------------------------------
echo '## step 2k: mirror the chart into a registry the lab runs'
if [ "${LAB_REGISTRY_RUNNING:-0}" != 1 ]; then
  run <<'CMD'
docker rm -f p07-01-registry >/dev/null 2>&1
docker pull -q 'registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3' >/dev/null
docker run -d --name p07-01-registry --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 --tmpfs /var/lib/registry:rw,uid=65532,gid=65532,size=256m -p 127.0.0.1:5001:5000 'registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3' >/dev/null && echo "registry started"
CMD
  # The docker run above prints nothing on failure but its own error, and the
  # wait loop below would not notice. Stop here unless the container is up.
  if [ "$(docker inspect -f '{{.State.Running}}' "$REG_NAME" 2>/dev/null)" != true ]; then
    echo "the registry container $REG_NAME is not running, so the lab cannot continue" >&2
    exit 2
  fi
fi
tries=0
until curl -fsS "http://$REG_ADDR/v2/" >/dev/null 2>&1 || [ $tries -ge 30 ]; do tries=$((tries + 1)); sleep 1; done
run <<'CMD'
curl -sS -o /dev/null -w 'registry answers /v2/ with HTTP %{http_code}\n' http://$REG_ADDR/v2/
CMD
run <<'CMD'
sig_tag=sha256-${CM_DIGEST#sha256:}.sig
oras cp --no-tty --to-plain-http $CM_REF@$CM_DIGEST $REG_ADDR/mirror/cert-manager:$CM_VERSION | tail -n 1
oras cp --no-tty --to-plain-http $CM_REF:$sig_tag $REG_ADDR/mirror/cert-manager:$sig_tag | tail -n 1
CMD
run <<'CMD'
mirror_digest=$(oras resolve --plain-http $REG_ADDR/mirror/cert-manager:$CM_VERSION)
echo "mirror tag $CM_VERSION serves $mirror_digest"
[ "$mirror_digest" = "$CM_DIGEST" ] && echo "same digest as upstream"
oras repo tags --plain-http $REG_ADDR/mirror/cert-manager
CMD
run <<'CMD'
cosign verify --signature-digest-algorithm sha512 --insecure-ignore-tlog --key cm.pem $REG_ADDR/mirror/cert-manager@$CM_DIGEST 2>/dev/null | jq -r '.[0].critical.image."docker-manifest-digest"'
mkdir mirror-pull && helm pull oci://$REG_ADDR/mirror/cert-manager --version $CM_VERSION --plain-http --verify --keyring cm.gpg -d mirror-pull | sed 's/ <[^>]*>//'
CMD
echo '# the other way to mirror: helm push builds a new manifest, so its digest is not upstream'"'"'s'
run <<'CMD'
helm push --plain-http cm/cert-manager-$CM_VERSION.tgz oci://$REG_ADDR/pushed
CMD
run <<'CMD'
oras manifest fetch --plain-http $REG_ADDR/pushed/cert-manager:$CM_VERSION | jq -r '.layers[] | .mediaType + " " + .digest'
mkdir pushed-pull && helm pull oci://$REG_ADDR/pushed/cert-manager --version $CM_VERSION --plain-http --verify --keyring cm.gpg -d pushed-pull 2>&1 | sed 's/ <[^>]*>//'
CMD

# ---------------------------------------------------------------------------
echo '## step 2l: pin the mirrored chart and its images by digest'
{
  while read -r img d; do
    case "$img" in
      cert-manager-controller) echo "image:"; echo "  digest: $d" ;;
      cert-manager-webhook) echo "webhook:"; echo "  image:"; echo "    digest: $d" ;;
      cert-manager-cainjector) echo "cainjector:"; echo "  image:"; echo "    digest: $d" ;;
      cert-manager-acmesolver) echo "acmesolver:"; echo "  image:"; echo "    digest: $d" ;;
      cert-manager-startupapicheck) echo "startupapicheck:"; echo "  image:"; echo "    digest: $d" ;;
    esac
  done < image-digests.txt
} > values-pinned.yaml
run <<'CMD'
cat values-pinned.yaml
CMD
run <<'CMD'
helm template cert-manager oci://$REG_ADDR/mirror/cert-manager@$CM_DIGEST --plain-http -n $NS --set crds.enabled=true -f values-pinned.yaml > review/pinned.yaml
grep -c '^kind:' review/pinned.yaml
grep -oE 'quay\.io/[^" ]+' review/pinned.yaml | sort | uniq -c | sed -E 's/(@sha256:[0-9a-f]{12})[0-9a-f]+/\1.../'
grep -c '@sha256:' review/pinned.yaml
CMD
run <<'CMD'
echo "lines that differ from the first render: $(diff review/cert-manager.yaml review/pinned.yaml | grep -c '^>')"
echo "of those, not about an image: $(diff review/cert-manager.yaml review/pinned.yaml | grep '^>' | grep -vc 'image')"
CMD
run <<'CMD'
mkdir by-digest && helm pull oci://$REG_ADDR/mirror/cert-manager@$CM_DIGEST --plain-http --verify --keyring cm.gpg -d by-digest 2>&1 | grep '^Error' | sed -E 's/(named ").*(")/\1<file named after the digest reference>\2/'
CMD
run <<'CMD'
helm pull oci://$REG_ADDR/mirror/cert-manager@$CM_DIGEST --plain-http -d by-digest >/dev/null 2>&1
echo "sha256 of the file pulled by digest: $(sha256sum by-digest/*.tgz | cut -d' ' -f1)"
echo "hash the verified signature covers:  ${verified#sha256:}"
oras manifest fetch --plain-http $REG_ADDR/mirror/cert-manager@$CM_DIGEST | jq -r '.layers[] | .mediaType + " " + .digest'
CMD

# ---------------------------------------------------------------------------
echo '## step 2m: a retag of the mirror, and what still holds'
echo '# deliberate action: push the repacked chart from step 2g over the tag the mirror serves'
run <<'CMD'
helm push --plain-http tamper/out/cert-manager-$CM_VERSION.tgz oci://$REG_ADDR/mirror
echo "the tag now serves $(oras resolve --plain-http $REG_ADDR/mirror/cert-manager:$CM_VERSION)"
CMD
run <<'CMD'
echo "images in a render from the tag:    $(helm template cert-manager oci://$REG_ADDR/mirror/cert-manager --version $CM_VERSION --plain-http -n $NS --set crds.enabled=true 2>/dev/null | grep -c 'registry.invalid')  point at registry.invalid"
echo "images in a render from the digest: $(helm template cert-manager oci://$REG_ADDR/mirror/cert-manager@$CM_DIGEST --plain-http -n $NS --set crds.enabled=true 2>/dev/null | grep -c 'registry.invalid')  point at registry.invalid"
CMD
run <<'CMD'
mkdir retag-pull && helm pull oci://$REG_ADDR/mirror/cert-manager --version $CM_VERSION --plain-http --verify --keyring cm.gpg -d retag-pull 2>&1 | grep '^Error'
CMD

# ---------------------------------------------------------------------------
echo '## step 2n: clean up'
if [ "${LAB_REGISTRY_RUNNING:-0}" != 1 ]; then
  run <<'CMD'
docker rm -f p07-01-registry
CMD
fi
echo "scratch directory removed on exit"
echo '## done'
