#!/usr/bin/env bash
# Chapter 11.12: PKI and workload identity. Tier A (kind).
#
# What it shows, in eight parts:
#   1  a CA hierarchy built with openssl: an offline root, an online
#      intermediate with a path length of zero and name constraints, and a
#      second intermediate for the mesh. A leaf outside the constraints is
#      refused by the verifier although the intermediate signed it. Revocation
#      with a CRL, against a certificate that is simply short-lived.
#   2  cert-manager: a CA ClusterIssuer on the intermediate, a Certificate, a
#      forced renewal, the metrics that an expiry alert reads, and a
#      CertificateRequest that cannot issue, debugged from the object chain.
#   3  trust-manager: a Bundle that copies a CA to labelled namespaces only.
#   4  ACME: cert-manager against Pebble, Let's Encrypt's test server, with an
#      HTTP-01 challenge that Pebble really validates.
#   5  A signer for PodCertificateRequest with a policy, a short lifetime, the
#      intermediate (never the root), and RBAC limited to its own signer name.
#   6  SPIRE: server, agent and CSI driver from the project's hardened chart, a
#      ClusterSPIFFEID, the registration entries it creates, an X509-SVID and a
#      JWT-SVID fetched from the Workload API and inspected.
#   7  A real SVID inside an Istio ambient mesh whose CA is cert-manager,
#      through istio-csr, read out of ztunnel.
#   8  An inventory of the non-human identities the lab itself created.
#
# Tier A: it runs only against a kind cluster you own (the kubectl context
# must start with kind-). It installs cluster-wide components (CRDs, webhooks,
# ClusterRoles), so it refuses to start when cert-manager, SPIRE or Istio is
# already there, and it removes what it installed. It creates namespaces named
# p11-12-*, each labelled before anything runs in it, and istio-system, which
# Istio's chart expects. Namespaces are restricted except p11-12-spire-system
# and istio-system, whose node agents need hostPath, host PID and root
# (security/namespace-exceptions.yaml). Nothing reaches a cloud: the ACME
# server is Pebble inside the cluster, and the only outbound traffic is the
# download of the pinned tools, charts and images.
#
# Tools are downloaded here at a pinned release and checked against the
# release's published SHA-256 (istioctl, cmctl) or the registry's digest or
# the chart repository's index digest (the Helm charts). Third-party images are
# pinned by digest. kubectl, Helm and openssl come from the machine.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Same, but the output is not shown (a step whose result a later step prints).
quiet() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >/dev/null 2>&1; echo; }
dbg() { echo "[dbg] $*" >&2; }

SUMMARY=${LAB_SUMMARY:-/dev/null}
sum() { echo "$*" >> "$SUMMARY"; }
FAILS=0
# expect DESCRIPTION COMMAND...: a quiet check whose result goes to the job
# summary. expect_fail passes when the command fails.
expect() { local d=$1; shift; if "$@" >/dev/null 2>&1; then sum "ok: $d"; else sum "FAILED: $d"; FAILS=$((FAILS + 1)); fi; }
expect_fail() { local d=$1; shift; if "$@" >/dev/null 2>&1; then sum "FAILED: $d"; FAILS=$((FAILS + 1)); else sum "ok: $d"; fi; }

PARTS=${LAB_PARTS:-1,2,3,4,5,6,7,8}
part_on() { case ",$PARTS," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

# Versions and digests. Every value was checked against the upstream source
# before it was written here.
CM_CHART_VERSION=v1.21.3
CM_CHART_DIGEST=sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
TM_CHART_VERSION=v0.26.0
TM_CHART_DIGEST=sha256:946c6e52f0a6e251c81102de83ffc6e0b11446193bed8670d4cdbfd3cecbc2e8
CSR_CHART_VERSION=v0.20.0
CSR_CHART_DIGEST=sha256:d9017fc3ae72f6a036bd42cc55593394a1d7a8f1cee3426b481a97f24ae588a6
SPIRE_CHART_VERSION=0.31.1
SPIRE_CHART_SHA256=fadcfc86674c88d83fd3a7a0d6379933fd1f6b0e5cd31b292e6e9571917ef6af
SPIRE_CRDS_VERSION=0.6.1
SPIRE_CRDS_SHA256=ce982e63fc375e392b014fc99e621a55442ab886052413e9bb052f72d66580a8
SPIRE_REPO=https://spiffe.github.io/helm-charts-hardened/
ISTIO_VERSION=1.32.1
CMCTL_VERSION=v2.6.2

BB=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662   # busybox, as in lab 05.01
PEBBLE=ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef   # pebble 2.10.3
SPIRE_AGENT_IMG=ghcr.io/spiffe/spire-agent@sha256:ab3a8ce70435374cc5d84c81eabf0278dc046ddbc0a736d59694ba9e5975b1b6   # spire-agent 1.16.0

NS_CM=p11-12-cert-manager
NS_PKI=p11-12-pki
NS_SPS=p11-12-spire-server
NS_SPY=p11-12-spire-system
NS_MESH=p11-12-mesh
NS_ISTIO=istio-system
SIGNER=lab.example.com/p11-12
CTB=lab.example.com:p11-12:root
TD=lab.example.org
PSA_V=v1.37

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin dl charts offline
export PATH="$work/bin:$PATH"
export HELM_REPOSITORY_CONFIG="$work/helm-repositories.yaml"
export HELM_REPOSITORY_CACHE="$work/helm-cache"
export HELM_CONFIG_HOME="$work/helm-config"
export HELM_REGISTRY_CONFIG="$work/helm-registry.json"
export KUBECTL_PAGER=cat

sha_check() { # sha256 file: print "file: OK" or "file: FAILED"
  if command -v sha256sum >/dev/null 2>&1; then echo "$1  $2" | sha256sum -c - ; else echo "$1  $2" | shasum -a 256 -c - ; fi
}

# Download one tool, check the SHA-256, unpack one member into bin/.
get_tool() { # name url sha256 member
  local name=$1 url=$2 sha=$3 member=$4 f
  f=${url##*/}
  curl -fsSL --retry 3 -o "dl/$f" "$url" || { echo "download of $name failed"; return 1; }
  (cd dl && sha_check "$sha" "$f") || return 1
  tar -xzf "dl/$f" -C dl "$member" 2>/dev/null || tar -xzf "dl/$f" -C dl --wildcards "*/$member" 2>/dev/null
  cp "dl/$member" "bin/$name" 2>/dev/null || cp dl/*/"$member" "bin/$name"
  chmod +x "bin/$name"
}

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    ISTIOCTL_ARCH=linux-amd64; ISTIOCTL_SHA=a658dc3b11cfcf765f4c7511a4be6783330825d19c16c2d518cdba6d7d9575ad
    CMCTL_ARCH=linux_amd64; CMCTL_SHA=8f7f92e28cfc506cd90a97976cb443f2e0f54136cbd4e7bbcf890b6b5ee53511 ;;
  Linux-aarch64|Linux-arm64)
    ISTIOCTL_ARCH=linux-arm64; ISTIOCTL_SHA=9c11f8c9a162582ad7c1216949e20e56fb6467e9a7b627e0f36dafbd63f59cd0
    CMCTL_ARCH=linux_arm64; CMCTL_SHA=1d53c93fde916268e055e7ef29a30bc52023cd1564593982797f67b490e827a5 ;;
  Darwin-arm64)
    ISTIOCTL_ARCH=osx-arm64; ISTIOCTL_SHA=f4d6748e7f01dca0317dc1af9c37bbc00132006637829ea450ce9132ba68b92c
    CMCTL_ARCH=darwin_arm64; CMCTL_SHA=bffccede78a27d8c5efc28aa8a71c5b9b243cd65753e1ea606c858b445a000a3 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

# Pull an OCI chart and check the registry digest against the pinned one.
pull_oci() { # ref version digest
  local out
  out=$(helm pull "$1" --version "$2" -d charts 2>&1); echo "$out" | grep -E '^(Pulled|Digest):'
  if echo "$out" | grep -q "Digest: $3"; then echo "digest matches the pinned value"; else echo "DIGEST MISMATCH, expected $3"; rm -f "charts/$(basename "$1")-$2.tgz"; return 1; fi
}
# Pull a chart from a classic repository and check its SHA-256 against the
# digest in the repository's index.yaml, pinned here.
pull_repo() { # chart version sha256
  helm pull "$1" --repo "$SPIRE_REPO" --version "$2" -d charts >/dev/null 2>&1
  (cd charts && sha_check "$3" "$1-$2.tgz") || { rm -f "charts/$1-$2.tgz"; return 1; }
}
# Fail closed: pull_oci and pull_repo delete a chart that failed its check.
# chart_gate, called after the block that printed the check, stops the lab if
# the file is gone, so no install below runs from a chart that was not verified.
chart_gate() { [ -s "$1" ] || { echo "$1 did not pass its digest check; stopping" >&2; exit 2; }; }

CLEAN_DONE=0
cleanup() {
  [ "$CLEAN_DONE" = 1 ] && return; CLEAN_DONE=1
  echo '## cleanup: remove what this run installed'
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null
  [ -n "$SIGNER_PID" ] && kill "$SIGNER_PID" 2>/dev/null
  kubectl delete namespace "$NS_MESH" "$NS_PKI" --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete clustertrustbundle "$CTB" --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterrolebinding p11-12-pcr-signer p11-12-ci-runner --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterrole p11-12-pcr-signer --ignore-not-found >/dev/null 2>&1
  kubectl delete bundle.trust.cert-manager.io --all --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterspiffeid p11-12-payments --ignore-not-found >/dev/null 2>&1
  kubectl delete clusterissuer p11-12-workload-ca p11-12-pebble p11-12-missing --ignore-not-found >/dev/null 2>&1
  if [ -x "$work/bin/istioctl" ]; then "$work/bin/istioctl" uninstall --purge -y >/dev/null 2>&1; fi
  helm uninstall cert-manager-istio-csr -n "$NS_CM" >/dev/null 2>&1
  helm uninstall trust-manager -n "$NS_CM" >/dev/null 2>&1
  helm uninstall spire -n "$NS_SPS" --no-hooks >/dev/null 2>&1
  helm uninstall spire-crds -n "$NS_SPS" >/dev/null 2>&1
  helm uninstall cert-manager -n "$NS_CM" >/dev/null 2>&1
  kubectl delete namespace "$NS_CM" "$NS_SPS" "$NS_SPY" "$NS_ISTIO" --ignore-not-found --wait=false >/dev/null 2>&1
  for crd in $(kubectl get crd -o name 2>/dev/null | grep -E 'cert-manager\.io|spire\.spiffe\.io|istio\.io'); do
    kubectl delete "$crd" --ignore-not-found --wait=false >/dev/null 2>&1
  done
  kubectl delete validatingwebhookconfiguration -l app.kubernetes.io/instance=cert-manager --ignore-not-found >/dev/null 2>&1
  kubectl delete validatingwebhookconfiguration p11-12-spire-server-spire-controller-manager-webhook --ignore-not-found >/dev/null 2>&1
  kubectl delete csidriver csi.spiffe.io --ignore-not-found >/dev/null 2>&1
  echo 'requested; namespace removal finishes in the background'
  cd / && rm -rf "$work"
}
trap cleanup EXIT

diag() { # label: a compact dump of what is not healthy, to stderr only
  { echo "[diag] $1"; kubectl get pods -A --no-headers 2>/dev/null | grep -E 'p11-12|istio-system' | grep -vE ' (Running|Completed) ' ; kubectl get events -A --field-selector type=Warning --no-headers 2>/dev/null | grep -E 'p11-12|istio-system' | tail -15; } >&2
}

ns_yaml() { # name enforce-level audit-and-warn-level [extra label line]
  cat <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    pod-security.kubernetes.io/enforce: $2
    pod-security.kubernetes.io/enforce-version: $PSA_V
    pod-security.kubernetes.io/audit: $3
    pod-security.kubernetes.io/audit-version: $PSA_V
    pod-security.kubernetes.io/warn: $3
    pod-security.kubernetes.io/warn-version: $PSA_V
$4
YAML
}

b64url_decode() { local s=$1; s=${s//-/+}; s=${s//_/\/}; case $(( ${#s} % 4 )) in 2) s="$s==" ;; 3) s="$s=" ;; esac; printf '%s' "$s" | base64 -d 2>/dev/null; }
export -f b64url_decode 2>/dev/null

# ---------------------------------------------------------------------------
echo '## step 0: tools, pinned and checked'
run <<'CMD'
kubectl config current-context | sed 's/^\(kind-\).*/\1<name>/'
CMD
run <<'CMD'
get_tool istioctl "https://github.com/istio/istio/releases/download/$ISTIO_VERSION/istioctl-$ISTIO_VERSION-$ISTIOCTL_ARCH.tar.gz" "$ISTIOCTL_SHA" istioctl && istioctl version --remote=false
CMD
run <<'CMD'
get_tool cmctl "https://github.com/cert-manager/cmctl/releases/download/$CMCTL_VERSION/cmctl_$CMCTL_ARCH.tar.gz" "$CMCTL_SHA" cmctl && cmctl version --client --short 2>&1 | head -1
CMD
# get_tool installs a tool only after its SHA-256 matched. Stop here if either
# is missing, before any later step runs. Nothing is installed yet, so the exit
# trap is dropped, as in the refusal below.
[ -x "$work/bin/istioctl" ] && [ -x "$work/bin/cmctl" ] \
  || { echo "a tool did not pass its SHA-256 check; stopping" >&2; trap - EXIT; rm -rf "$work"; exit 2; }
echo '## step 0b: the cluster must not already hold cert-manager, SPIRE or Istio'
leftover=$(kubectl get crd -o name 2>/dev/null | grep -E 'cert-manager\.io|spire\.spiffe\.io|istio\.io' | wc -l | tr -d ' ')
leftover_ns=$(kubectl get ns --no-headers 2>/dev/null | awk '$1 ~ /^p11-12-/ || $1=="istio-system" {print $1}' | wc -l | tr -d ' ')
echo "cluster-wide CRDs from these components: $leftover; namespaces from an earlier run or from Istio: $leftover_ns"
if [ "$leftover" != 0 ] || [ "$leftover_ns" != 0 ]; then
  echo "refusing to run: this lab installs and removes cert-manager, SPIRE and Istio. Use a fresh kind cluster." >&2
  trap - EXIT; rm -rf "$work"; exit 2
fi
echo

# ---------------------------------------------------------------------------
if part_on 1; then
t1=$SECONDS
echo '## part 1: a CA hierarchy, built with openssl'
echo '## step 1: the offline root signs two intermediates, then goes offline'
# The root key is encrypted and kept in offline/, which no later step mounts or
# uploads. In production it sits in an HSM or on air-gapped media; the lab's
# passphrase is a throwaway.
ROOTPASS=lab-only-throwaway
export ROOTPASS
cat > root.ext <<'E'
basicConstraints=critical,CA:true,pathlen:1
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
E
cat > int-workload.ext <<'E'
basicConstraints=critical,CA:true,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
nameConstraints=critical,permitted;DNS:p11-12.test,permitted;URI:lab.example.com
E
cat > int-mesh.ext <<'E'
basicConstraints=critical,CA:true,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
E
openssl ecparam -name secp384r1 -genkey -noout 2>/dev/null | openssl pkcs8 -topk8 -v2 aes-256-cbc -passout env:ROOTPASS -out offline/root.key 2>/dev/null
openssl req -x509 -new -key offline/root.key -passin env:ROOTPASS -sha384 -days 3650 -subj "/O=p11-12 lab/CN=p11-12 offline root" -addext "basicConstraints=critical,CA:true,pathlen:1" -addext "keyUsage=critical,keyCertSign,cRLSign" -out root.crt 2>/dev/null
for n in workload mesh; do
  openssl ecparam -name prime256v1 -genkey -noout -out int-$n.key 2>/dev/null
  openssl req -new -key int-$n.key -subj "/O=p11-12 lab/CN=p11-12 $n intermediate" -out int-$n.csr 2>/dev/null
  openssl x509 -req -in int-$n.csr -CA root.crt -CAkey offline/root.key -passin env:ROOTPASS -CAcreateserial -days 365 -sha384 -extfile int-$n.ext -out int-$n.crt 2>/dev/null
done
run <<'CMD'
openssl x509 -in root.crt -noout -subject -issuer -ext basicConstraints
CMD
run <<'CMD'
openssl x509 -in int-workload.crt -noout -subject -issuer -ext basicConstraints,nameConstraints
CMD
run <<'CMD'
openssl x509 -in int-mesh.crt -noout -subject -issuer -ext basicConstraints
CMD

echo '## step 2: leaves from the workload intermediate, and the verifier checking the constraints'
mkdir -p db/certs && : > db/index.txt && echo 1000 > db/serial && echo 1000 > db/crlnumber
cat > int-ca.cnf <<'E'
[ca]
default_ca = CA_default
[CA_default]
database = db/index.txt
new_certs_dir = db/certs
serial = db/serial
crlnumber = db/crlnumber
certificate = int-workload.crt
private_key = int-workload.key
default_md = sha256
policy = policy_any
unique_subject = no
copy_extensions = none
[policy_any]
commonName = optional
E
issue_leaf() { # name san lifetime-hours
  local n=$1 san=$2 h=$3
  openssl ecparam -name prime256v1 -genkey -noout -out "$n.key" 2>/dev/null
  openssl req -new -key "$n.key" -subj "/CN=$n" -out "$n.csr" 2>/dev/null
  printf 'subjectAltName=%s\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=critical,CA:false\n' "$san" > "$n.ext"
  openssl ca -batch -config int-ca.cnf -notext -in "$n.csr" -out "$n.crt" -startdate "$(date -u +%Y%m%d%H%M%SZ)" -enddate "$(date -u -d "+$h hours" +%Y%m%d%H%M%SZ 2>/dev/null || date -u -v+${h}H +%Y%m%d%H%M%SZ)" -extfile "$n.ext" >/dev/null 2>&1
}
issue_leaf catalog DNS:catalog.p11-12.test 1
issue_leaf outsider DNS:login.bank.example 1
run <<'CMD'
openssl x509 -in catalog.crt -noout -subject -issuer -dates -ext subjectAltName
CMD
echo '## step 2a: a leaf inside the permitted names verifies against the root alone'
run <<'CMD'
openssl verify -CAfile root.crt -untrusted int-workload.crt catalog.crt
CMD
echo '## step 2b: deliberate: the intermediate signed a name outside its constraint, and the verifier refuses it'
run <<'CMD'
openssl x509 -in outsider.crt -noout -subject -ext subjectAltName
CMD
run <<'CMD'
openssl verify -CAfile root.crt -untrusted int-workload.crt outsider.crt
CMD

echo '## step 3: revocation needs a CRL that every verifier fetches; expiry needs nothing'
run <<'CMD'
openssl ca -config int-ca.cnf -revoke catalog.crt -crl_reason keyCompromise 2>&1 | tail -1
CMD
run <<'CMD'
openssl ca -config int-ca.cnf -gencrl -crldays 1 -out int-workload.crl 2>&1 | tail -1
CMD
run <<'CMD'
openssl crl -in int-workload.crl -noout -issuer -nextupdate
CMD
run <<'CMD'
openssl verify -crl_check -CRLfile int-workload.crl -CAfile root.crt -untrusted int-workload.crt catalog.crt
CMD
issue_leaf shortlived DNS:shortlived.p11-12.test 1
run <<'CMD'
openssl verify -CAfile root.crt -untrusted int-workload.crt shortlived.crt
CMD
run <<'CMD'
openssl verify -attime $(( $(date +%s) + 7200 )) -CAfile root.crt -untrusted int-workload.crt shortlived.crt
CMD
expect "part 1: a leaf inside the name constraints verifies" openssl verify -CAfile root.crt -untrusted int-workload.crt shortlived.crt
expect_fail "part 1: a leaf outside the name constraints is refused" openssl verify -CAfile root.crt -untrusted int-workload.crt outsider.crt
expect_fail "part 1: a revoked leaf is refused with the CRL" openssl verify -crl_check -CRLfile int-workload.crl -CAfile root.crt -untrusted int-workload.crt catalog.crt
expect_fail "part 1: an expired leaf is refused" openssl verify -attime $(( $(date +%s) + 7200 )) -CAfile root.crt -untrusted int-workload.crt shortlived.crt
sum "part 1: openssl hierarchy ($((SECONDS - t1)) s)"
fi


# ---------------------------------------------------------------------------
# Parts 2 to 8 need the cluster. Namespaces first, labelled before anything
# runs in them, then cert-manager, which parts 2 to 5 and 7 share.
cluster_parts=0
for p in 2 3 4 5 6 7 8; do part_on "$p" && cluster_parts=1; done
if [ "$cluster_parts" = 1 ]; then
t2=$SECONDS
echo '## part 2: cert-manager on the workload intermediate'
echo '## step 1: namespaces, labelled before anything runs in them'
{
  # registry: p11-12-cert-manager restricted
  ns_yaml "$NS_CM" restricted restricted; echo '---'
  # registry: p11-12-pki restricted
  ns_yaml "$NS_PKI" restricted restricted "    p11-12-trust: enabled"; echo '---'
  # registry: p11-12-mesh restricted
  ns_yaml "$NS_MESH" restricted restricted "    istio.io/dataplane-mode: ambient"; echo '---'
  # registry: p11-12-spire-server restricted
  ns_yaml "$NS_SPS" restricted restricted; echo '---'
  # registry: p11-12-spire-system privileged
  ns_yaml "$NS_SPY" privileged restricted; echo '---'
  # registry: istio-system privileged
  ns_yaml "$NS_ISTIO" privileged privileged
} > namespaces.yaml
# Istio's node agents and SPIRE's agent need privileges that restricted and
# baseline refuse. Their two namespaces are privileged; p11-12-spire-system
# keeps audit and warn at restricted so the install names what it needed.
run <<'CMD'
kubectl apply -f namespaces.yaml
CMD
run <<'CMD'
kubectl get ns -l 'pod-security.kubernetes.io/enforce' -L pod-security.kubernetes.io/enforce --no-headers | grep -E 'p11-12|istio-system' | awk '{print $1, $NF}'
CMD

echo '## step 2: install cert-manager from the pinned chart, every image pinned by digest'
run <<'CMD'
pull_oci oci://quay.io/jetstack/charts/cert-manager "$CM_CHART_VERSION" "$CM_CHART_DIGEST"
CMD
chart_gate "charts/cert-manager-$CM_CHART_VERSION.tgz"
cat > cm-values.yaml <<'YAML'
crds:
  enabled: true
  keep: false
global:
  leaderElection:
    namespace: p11-12-cert-manager
image:
  digest: sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc  # cert-manager-controller v1.21.3
webhook:
  image:
    digest: sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458  # cert-manager-webhook v1.21.3
cainjector:
  image:
    digest: sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f  # cert-manager-cainjector v1.21.3
acmesolver:
  image:
    digest: sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7  # cert-manager-acmesolver v1.21.3
startupapicheck:
  image:
    digest: sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1  # cert-manager-startupapicheck v1.21.3
YAML
run <<'CMD'
helm install cert-manager "charts/cert-manager-$CM_CHART_VERSION.tgz" -n "$NS_CM" -f cm-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|NAMESPACE|REVISION):|has been deployed'
CMD
run <<'CMD'
kubectl get pods -n "$NS_CM" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[bcdfghjklmnpqrstvwxz2456789]{8,10}-[bcdfghjklmnpqrstvwxz2456789]{5} / /'
CMD
run <<'CMD'
cmctl check api --wait=2m
CMD
diag "after cert-manager install"

echo '## step 3: the intermediate becomes a CA ClusterIssuer; the root never enters the cluster'
quiet <<'CMD'
kubectl create secret tls p11-12-workload-ca -n "$NS_CM" --cert=int-workload.crt --key=int-workload.key
CMD
cat > issuer.yaml <<'YAML'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p11-12-workload-ca
spec:
  ca:
    secretName: p11-12-workload-ca
YAML
run <<'CMD'
kubectl apply -f issuer.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready clusterissuer/p11-12-workload-ca --timeout=60s
CMD

echo '## step 4: a Certificate, one hour long, renewed 50 minutes before it ends'
cat > catalog-cert.yaml <<'YAML'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: catalog
  namespace: p11-12-pki
spec:
  secretName: catalog-tls
  duration: 1h
  renewBefore: 50m
  dnsNames:
    - catalog.p11-12.test
  privateKey:
    algorithm: ECDSA
    size: 256
    rotationPolicy: Always
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-workload-ca
YAML
run <<'CMD'
kubectl apply -f catalog-cert.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready certificate/catalog -n "$NS_PKI" --timeout=120s
CMD
run <<'CMD'
kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='revision={.status.revision} notAfter={.status.notAfter} renewalTime={.status.renewalTime}{"\n"}'
CMD
run <<'CMD'
cmctl status certificate catalog -n "$NS_PKI" 2>&1 | sed -n '1,14p'
CMD
kubectl get secret catalog-tls -n "$NS_PKI" -o jsonpath='{.data.tls\.crt}' | base64 -d > catalog-issued-1.pem
run <<'CMD'
openssl x509 -in catalog-issued-1.pem -noout -serial -issuer -dates -ext subjectAltName
CMD
run <<'CMD'
openssl verify -CAfile root.crt -untrusted int-workload.crt catalog-issued-1.pem
CMD

echo '## step 5: force a renewal, and watch the revision, the serial and the key change'
run <<'CMD'
cmctl renew catalog -n "$NS_PKI"
CMD
for i in $(seq 1 60); do
  rev=$(kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='{.status.revision}' 2>/dev/null)
  [ "${rev:-0}" -ge 2 ] && break
  sleep 2
done
run <<'CMD'
kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='revision={.status.revision} notAfter={.status.notAfter}{"\n"}'
CMD
kubectl get secret catalog-tls -n "$NS_PKI" -o jsonpath='{.data.tls\.crt}' | base64 -d > catalog-issued-2.pem
run <<'CMD'
for f in catalog-issued-1.pem catalog-issued-2.pem; do openssl x509 -in $f -noout -serial; done
CMD
run <<'CMD'
for f in catalog-issued-1.pem catalog-issued-2.pem; do openssl x509 -in $f -noout -pubkey | openssl sha256 | cut -c1-30; done
CMD

echo '## step 6: the metrics an expiry alert reads'
run <<'CMD'
kubectl get --raw "/api/v1/namespaces/$NS_CM/services/cert-manager:9402/proxy/metrics" | grep -E '^certmanager_certificate_(ready_status|expiration_timestamp_seconds|renewal_timestamp_seconds)\{.*name="catalog"' | sed -E 's/issuer_group="[^"]*",//; s/issuer_kind="[^"]*",//'
CMD
run <<'CMD'
kubectl get --raw "/api/v1/namespaces/$NS_CM/services/cert-manager:9402/proxy/metrics" | awk -v now="$(date +%s)" '/^certmanager_certificate_expiration_timestamp_seconds\{.*name="catalog"/ {printf "catalog expires in %d minutes\n", ($NF - now) / 60}'
CMD

echo '## step 7: deliberate: a Certificate whose issuer does not exist, debugged from the object chain'
cat > broken-cert.yaml <<'YAML'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: broken
  namespace: p11-12-pki
spec:
  secretName: broken-tls
  duration: 1h
  dnsNames:
    - broken.p11-12.test
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-missing
YAML
run <<'CMD'
kubectl apply -f broken-cert.yaml
CMD
for i in $(seq 1 30); do
  [ -n "$(kubectl get certificaterequest -n "$NS_PKI" -o name 2>/dev/null | grep broken)" ] && break
  sleep 1
done
sleep 3
run <<'CMD'
kubectl get certificate broken -n "$NS_PKI"
CMD
run <<'CMD'
kubectl get certificaterequest -n "$NS_PKI" | awk 'NR == 1 || /broken/ {print $1, $2, $3, $4, $5}'
CMD
run <<'CMD'
kubectl get certificaterequest -n "$NS_PKI" -o jsonpath='{range .items[?(@.spec.issuerRef.name=="p11-12-missing")]}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}'
CMD
echo '## step 7b: the fix is to point the Certificate at the issuer that exists'
run <<'CMD'
kubectl patch certificate broken -n "$NS_PKI" --type=merge -p '{"spec":{"issuerRef":{"name":"p11-12-workload-ca"}}}'
CMD
run <<'CMD'
kubectl wait --for=condition=Ready certificate/broken -n "$NS_PKI" --timeout=90s
CMD

echo '## step 8: deliberate: a name outside the intermediates constraint. cert-manager issues it, the verifier refuses it'
cat > outsider-cert.yaml <<'YAML'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: outsider
  namespace: p11-12-pki
spec:
  secretName: outsider-tls
  duration: 1h
  dnsNames:
    - login.bank.example
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-workload-ca
YAML
run <<'CMD'
kubectl apply -f outsider-cert.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready certificate/outsider -n "$NS_PKI" --timeout=90s
CMD
kubectl get secret outsider-tls -n "$NS_PKI" -o jsonpath='{.data.tls\.crt}' | base64 -d > outsider-issued.pem
run <<'CMD'
openssl verify -CAfile root.crt -untrusted int-workload.crt outsider-issued.pem
CMD
expect "part 2: the forced renewal made revision 2" test "$(kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='{.status.revision}')" -ge 2
expect "part 2: the issued chain verifies against the root" openssl verify -CAfile root.crt -untrusted int-workload.crt catalog-issued-2.pem
expect "part 2: the fixed Certificate is Ready" kubectl wait --for=condition=Ready certificate/broken -n "$NS_PKI" --timeout=5s
expect_fail "part 2: the certificate for an outside name fails verification" openssl verify -CAfile root.crt -untrusted int-workload.crt outsider-issued.pem
sum "part 2: cert-manager ($((SECONDS - t2)) s)"
diag "after part 2"
fi

# ---------------------------------------------------------------------------
if part_on 3; then
t3=$SECONDS
echo '## part 3: trust-manager distributes the root to labelled namespaces only'
echo '## step 1: install trust-manager from the pinned chart'
run <<'CMD'
pull_oci oci://quay.io/jetstack/charts/trust-manager "$TM_CHART_VERSION" "$TM_CHART_DIGEST"
CMD
chart_gate "charts/trust-manager-$TM_CHART_VERSION.tgz"
cat > tm-values.yaml <<'YAML'
image:
  digest: sha256:783afe31d39f122a811b96ac3aedab9f358488088df21622ae5b057b4a38b5c2  # trust-manager v0.26.0
defaultPackageImage:
  digest: sha256:477cc69ef6a026b90a6d67d4ac7114735c5f66edf1cc97e68b9da599adf231af  # trust-pkg-debian-trixie 20250419-deb13u1.1
app:
  trust:
    namespace: p11-12-cert-manager
YAML
run <<'CMD'
helm install trust-manager "charts/trust-manager-$TM_CHART_VERSION.tgz" -n "$NS_CM" -f tm-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION):|deployed successfully'
CMD
echo '## step 2: a Bundle whose source is a ConfigMap holding the root'
quiet <<'CMD'
kubectl create configmap p11-12-root -n "$NS_CM" --from-file=root.pem=root.crt
CMD
cat > bundle.yaml <<'YAML'
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-roots
spec:
  sources:
    - configMap:
        name: p11-12-root
        key: root.pem
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
YAML
# The webhook answers a few seconds after the Deployment is Available.
for i in $(seq 1 30); do
  kubectl apply --dry-run=server -f bundle.yaml >/dev/null 2>&1 && break
  sleep 2
done
run <<'CMD'
kubectl apply -f bundle.yaml
CMD
for i in $(seq 1 30); do kubectl get configmap p11-12-roots -n "$NS_PKI" >/dev/null 2>&1 && break; sleep 2; done
run <<'CMD'
kubectl get bundle p11-12-roots
CMD
run <<'CMD'
kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
CMD
echo '## step 3: the namespace without the label gets nothing'
run <<'CMD'
kubectl get configmap p11-12-roots -n "$NS_MESH"
CMD
echo '## step 4: a second root joins the source, as in a root rotation, and the target follows'
# Only roots go into a bundle: an intermediate in a trust store becomes a root
# that is hard to rotate (trust-manager's own advice).
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -nodes -days 3650 -subj "/O=p11-12 lab/CN=p11-12 next root" -addext "basicConstraints=critical,CA:true,pathlen:1" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout root2.key -out root2.crt 2>/dev/null
run <<'CMD'
kubectl create configmap p11-12-root -n "$NS_CM" --from-file=root.pem=root.crt --from-file=next-root.pem=root2.crt --dry-run=client -o yaml | kubectl replace -f -
CMD
cat > bundle2.yaml <<'YAML'
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-roots
spec:
  sources:
    - configMap:
        name: p11-12-root
        includeAllKeys: true
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
YAML
quiet <<'CMD'
kubectl apply -f bundle2.yaml
CMD
for i in $(seq 1 30); do
  n=$(kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' 2>/dev/null | grep -c 'BEGIN CERTIFICATE')
  [ "$n" = 2 ] && break; sleep 2
done
run <<'CMD'
kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
CMD
echo '## step 5: the default public CA package, and how old the package is'
cat > bundle-public.yaml <<'YAML'
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-public-roots
spec:
  sources:
    - useDefaultCAs: true
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
YAML
quiet <<'CMD'
kubectl apply -f bundle-public.yaml
CMD
for i in $(seq 1 30); do kubectl get configmap p11-12-public-roots -n "$NS_PKI" >/dev/null 2>&1 && break; sleep 2; done
run <<'CMD'
kubectl get configmap p11-12-public-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
CMD
run <<'CMD'
kubectl get pods -n "$NS_CM" -l app.kubernetes.io/name=trust-manager -o jsonpath='{.items[0].spec.initContainers[0].image}{"\n"}' | sed -E 's/@sha256:[0-9a-f]+//'
CMD
expect "part 3: the labelled namespace holds two certificates" test "$(kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE')" = 2
expect_fail "part 3: the unlabelled namespace holds nothing" kubectl get configmap p11-12-roots -n "$NS_MESH"
sum "part 3: trust-manager ($((SECONDS - t3)) s)"
diag "after part 3"
fi

# ---------------------------------------------------------------------------
if part_on 4; then
t4=$SECONDS
echo '## part 4: ACME with HTTP-01, against Pebble inside the cluster'
echo '## step 1: Pebble, the Let'"'"'s Encrypt test server, as a restricted Deployment'
# Pebble's ACME endpoint needs a certificate the ACME client trusts. The lab
# makes one for the Service name and gives the same file to cert-manager as the
# issuer's caBundle.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=pebble" -addext "subjectAltName=DNS:pebble.p11-12-pki.svc,DNS:pebble.p11-12-pki.svc.cluster.local" -keyout pebble.key -out pebble.crt 2>/dev/null
quiet <<'CMD'
kubectl create secret tls pebble-tls -n "$NS_PKI" --cert=pebble.crt --key=pebble.key
CMD
cat > pebble.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pebble
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pebble-config
  namespace: p11-12-pki
data:
  pebble-config.json: |
    {
      "pebble": {
        "listenAddress": "0.0.0.0:14000",
        "managementListenAddress": "0.0.0.0:15000",
        "certificate": "/etc/pebble-tls/tls.crt",
        "privateKey": "/etc/pebble-tls/tls.key",
        "httpPort": 80,
        "tlsPort": 443,
        "ocspResponderURL": "",
        "externalAccountBindingRequired": false,
        "retryAfter": {"authz": 3, "order": 5},
        "keyAlgorithm": "ecdsa",
        "profiles": {
          "default": {"description": "the default profile", "validityPeriod": 7776000}
        }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pebble
  namespace: p11-12-pki
  labels:
    app.kubernetes.io/name: pebble
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: pebble
  template:
    metadata:
      labels:
        app.kubernetes.io/name: pebble
    spec:
      serviceAccountName: pebble
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pebble
          image: $PEBBLE
          args: ["-config", "/etc/pebble/pebble-config.json"]
          env:
            - name: PEBBLE_VA_NOSLEEP
              value: "1"
            - name: PEBBLE_WFE_NONCEREJECT
              value: "0"
          ports:
            - name: acme
              containerPort: 14000
            - name: management
              containerPort: 15000
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: config
              mountPath: /etc/pebble
              readOnly: true
            - name: tls
              mountPath: /etc/pebble-tls
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: config
          configMap:
            name: pebble-config
        - name: tls
          secret:
            secretName: pebble-tls
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pebble
  namespace: p11-12-pki
spec:
  selector:
    app.kubernetes.io/name: pebble
  ports:
    - name: acme
      port: 14000
      targetPort: acme
    - name: management
      port: 15000
      targetPort: management
YAML
run <<'CMD'
kubectl apply -f pebble.yaml
CMD
run <<'CMD'
kubectl rollout status deployment/pebble -n "$NS_PKI" --timeout=120s
CMD

echo '## step 2: an ACME ClusterIssuer that solves HTTP-01 challenges'
cat > acme-issuer.yaml <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p11-12-pebble
spec:
  acme:
    server: https://pebble.p11-12-pki.svc:14000/dir
    caBundle: $(base64 < pebble.crt | tr -d '\n')
    privateKeySecretRef:
      name: p11-12-pebble-account
    solvers:
      - http01:
          ingress:
            serviceType: ClusterIP
YAML
run <<'CMD'
kubectl apply -f acme-issuer.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready clusterissuer/p11-12-pebble --timeout=90s
CMD
run <<'CMD'
kubectl get clusterissuer p11-12-pebble -o jsonpath='{.status.acme.uri}{"\n"}' | sed 's#/[0-9a-f-]*$#/<account>#'
CMD

echo '## step 3: a Certificate for a name that Pebble can reach and validate'
# The HTTP-01 solver Pod gets a random name, so the lab gives it a stable one: a
# Service named shop that selects the solver Pod and answers on port 80. Pebble
# resolves the name with the cluster DNS and fetches the token from it.
cat > shop.yaml <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: shop
  namespace: p11-12-pki
spec:
  selector:
    acme.cert-manager.io/http01-solver: "true"
  ports:
    - name: http
      port: 80
      targetPort: 8089
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: shop
  namespace: p11-12-pki
spec:
  secretName: shop-tls
  dnsNames:
    - shop.p11-12-pki.svc.cluster.local
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-pebble
YAML
run <<'CMD'
kubectl apply -f shop.yaml
CMD
for i in $(seq 1 90); do
  [ -n "$(kubectl get challenge -n "$NS_PKI" -o name 2>/dev/null)" ] && [ -n "$(kubectl get pods -n "$NS_PKI" -l acme.cert-manager.io/http01-solver=true -o name 2>/dev/null)" ] && break
  sleep 1
done
echo '## step 4: while the challenge is open, the objects cert-manager made for it'
run <<'CMD'
kubectl get challenge -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/'
CMD
run <<'CMD'
kubectl get pods,svc,ingress -n "$NS_PKI" -l acme.cert-manager.io/http01-solver=true --no-headers 2>&1 | awk '{print $1}' | sed -E 's/cm-acme-http-solver-[a-z0-9]+/cm-acme-http-solver-<id>/'
CMD
kubectl wait --for=condition=Ready certificate/shop -n "$NS_PKI" --timeout=180s >/dev/null 2>&1
echo '## step 5: the Order, the challenge types Pebble offered, and the certificate'
run <<'CMD'
kubectl get order -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/' | awk '{print $1, $2}'
CMD
run <<'CMD'
kubectl get order -n "$NS_PKI" -o json | jq -c '.items[0].status | {state, offered: [.authorizations[].challenges[].type]}'
CMD
run <<'CMD'
kubectl wait --for=condition=Ready certificate/shop -n "$NS_PKI" --timeout=10s
CMD
kubectl get secret shop-tls -n "$NS_PKI" -o jsonpath='{.data.tls\.crt}' | base64 -d > shop-issued.pem
run <<'CMD'
openssl x509 -in shop-issued.pem -noout -issuer -ext subjectAltName | sed -E 's/(Pebble Intermediate CA) [0-9a-f]+/\1 <id>/'
CMD
run <<'CMD'
openssl x509 -in shop-issued.pem -noout -startdate -enddate
CMD
expect "part 4: the ACME certificate is Ready" kubectl wait --for=condition=Ready certificate/shop -n "$NS_PKI" --timeout=5s
sum "part 4: ACME against Pebble ($((SECONDS - t4)) s)"
diag "after part 4"
fi

# ---------------------------------------------------------------------------
if part_on 5; then
t5=$SECONDS
echo '## part 5: a signer for PodCertificateRequest with a policy and its own RBAC'
SIGNER_AS="system:serviceaccount:$NS_PKI:pcr-signer"
sk() { kubectl --as="$SIGNER_AS" "$@"; }
ts_after() { local f="${2#+}"; date -u -d "@$(( $(date +%s) + $1 ))" +"$f" 2>/dev/null || date -u -r "$(( $(date +%s) + $1 ))" +"$f"; }

echo '## step 1: the signer is a ServiceAccount that may sign for one signer name and nothing else'
cat > signer-rbac.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pcr-signer
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: payments
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: intruder
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-12-pcr-signer
rules:
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests/status"]
    verbs: ["update"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["signers"]
    resourceNames: ["lab.example.com/p11-12"]
    verbs: ["sign"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-12-pcr-signer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p11-12-pcr-signer
subjects:
  - kind: ServiceAccount
    name: pcr-signer
    namespace: p11-12-pki
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["pcr-signer-policy"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: pcr-signer-policy
subjects:
  - kind: ServiceAccount
    name: pcr-signer
    namespace: p11-12-pki
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
data:
  allowed: |
    p11-12-pki/payments
YAML
run <<'CMD'
kubectl apply -f signer-rbac.yaml
CMD
sar() { # signer-name verb resource
  cat > sar.yaml <<YAML
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: $SIGNER_AS
  resourceAttributes:
    group: certificates.k8s.io
    resource: $3
    verb: $2
    name: $1
YAML
  kubectl create -f sar.yaml -o jsonpath='{.status.allowed}{"\n"}'
}
export -f sar 2>/dev/null
run <<'CMD'
sar lab.example.com/p11-12 sign signers
CMD
echo '## step 1b: deliberate: the same ServiceAccount asks to sign for another signer name'
run <<'CMD'
sar lab.example.com/other sign signers
CMD

echo '## step 2: a trust bundle linked to the signer, and two Pods that ask for a certificate'
{
  printf 'apiVersion: certificates.k8s.io/v1\nkind: ClusterTrustBundle\nmetadata:\n  name: %s\nspec:\n  signerName: %s\n  trustBundle: |\n' "$CTB" "$SIGNER"
  sed 's/^/    /' root.crt
} > ctb.yaml
run <<'CMD'
kubectl apply -f ctb.yaml
CMD
pcr_pod() { # name serviceaccount
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: p11-12-pki
spec:
  serviceAccountName: $2
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BB  # busybox, as in lab 05.01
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
      volumeMounts:
        - name: identity
          mountPath: /var/run/identity
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: identity
      projected:
        sources:
          - podCertificate:
              signerName: $SIGNER
              keyType: ECDSAP256
              maxExpirationSeconds: 3600
              credentialBundlePath: credentialbundle.pem
          - clusterTrustBundle:
              signerName: $SIGNER
              labelSelector:
                matchLabels: {}
              path: ca.pem
    - name: tmp
      emptyDir: {}
YAML
}
{ pcr_pod payments payments; echo '---'; pcr_pod intruder intruder; } > pcr-pods.yaml
run <<'CMD'
kubectl apply -f pcr-pods.yaml
CMD

# The signer: for each pending request of its signer name, read the request,
# check the key type, apply the policy, and issue from the intermediate for at
# most one hour, or deny with a reason. It runs as the signer's ServiceAccount.
# The kube-apiserver has already checked the proof of possession in the request.
iso_of() { # an openssl date such as "Dec 10 23:01:41 2026 GMT" to ISO 8601
  date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -j -f "%b %e %T %Y %Z" "$1" +%Y-%m-%dT%H:%M:%SZ
}
pcr_status() { # request-json status-json: write the status through the status subresource
  jq --argjson st "$2" '.status = $st' <<<"$1" | sk replace --subresource=status -f -
}
pcr_sign_pending() {
  local names name json sa max life allowed now_s nb na br chain_json
  names=$(sk get podcertificaterequests -n "$NS_PKI" -o json | jq -r --arg s "$SIGNER" '.items[] | select(.spec.signerName==$s) | select((.status.certificateChain // "")=="") | select(((.status.conditions // []) | length)==0) | .metadata.name')
  allowed=$(sk get configmap pcr-signer-policy -n "$NS_PKI" -o jsonpath='{.data.allowed}')
  for name in $names; do
    json=$(sk get podcertificaterequest "$name" -n "$NS_PKI" -o json)
    sa=$(jq -r '.spec.serviceAccountName' <<<"$json")
    max=$(jq -r '.spec.maxExpirationSeconds' <<<"$json")
    jq -r '.spec.stubPKCS10Request' <<<"$json" | base64 -d | openssl req -inform DER -out "$name.csr"
    now_s=$(ts_after 0 +%Y-%m-%dT%H:%M:%SZ)
    if ! openssl req -in "$name.csr" -noout -text | grep -q 'prime256v1'; then
      pcr_status "$json" "$(jq -nc --arg t "$now_s" '{conditions:[{type:"Denied",status:"True",reason:"UnsupportedKeyType",message:"this signer issues for ECDSAP256 keys only",lastTransitionTime:$t}]}')"
    elif ! grep -qx "$NS_PKI/$sa" <<<"$allowed"; then
      pcr_status "$json" "$(jq -nc --arg t "$now_s" '{conditions:[{type:"Denied",status:"True",reason:"NotInPolicy",message:"the ServiceAccount is not listed in the signer policy",lastTransitionTime:$t}]}')"
    else
      life=$max; [ "$life" -gt 3600 ] && life=3600
      printf 'subjectAltName=URI:spiffe://lab.example.com/ns/%s/sa/%s\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=critical,CA:false\n' "$NS_PKI" "$sa" > "$name.ext"
      openssl ca -batch -config int-ca.cnf -notext -in "$name.csr" -out "$name.crt" -startdate "$(ts_after 0 +%Y%m%d%H%M%SZ)" -enddate "$(ts_after "$life" +%Y%m%d%H%M%SZ)" -extfile "$name.ext" || continue
      cat "$name.crt" int-workload.crt > "$name.chain"
      nb=$(iso_of "$(openssl x509 -in "$name.crt" -noout -startdate | cut -d= -f2)")
      na=$(iso_of "$(openssl x509 -in "$name.crt" -noout -enddate | cut -d= -f2)")
      br=$(ts_after "${PCR_REFRESH_IN:-660}" +%Y-%m-%dT%H:%M:%SZ)
      chain_json=$(jq -nc --rawfile chain "$name.chain" --arg nb "$nb" --arg na "$na" --arg br "$br" --arg t "$now_s" '{certificateChain:$chain,notBefore:$nb,notAfter:$na,beginRefreshAt:$br,conditions:[{type:"Issued",status:"True",reason:"Issued",message:"issued by the p11-12 signer",lastTransitionTime:$t}]}')
      pcr_status "$json" "$chain_json"
    fi
  done
}
# One pass in the foreground first, with its errors shown in the job log, then a
# loop in the background for the refresh the kubelet asks for later.
for i in $(seq 1 60); do
  [ "$(kubectl get podcertificaterequests -n "$NS_PKI" --no-headers 2>/dev/null | wc -l | tr -d ' ')" -ge 2 ] && break
  sleep 2
done
pcr_sign_pending 2>&1 | sed 's/^/[signer] /' >&2
touch pcr.run
( while [ -f pcr.run ]; do pcr_sign_pending >/dev/null 2>>pcr-signer.err; sleep 3; done ) &
SIGNER_PID=$!

kubectl wait --for=condition=Ready pod/payments -n "$NS_PKI" --timeout=150s >/dev/null 2>&1
echo '## step 3: the signer answered both; one request was issued and one denied'
run <<'CMD'
kubectl get podcertificaterequests -n "$NS_PKI" -o json | jq -r '.items[] | [.spec.podName, .spec.serviceAccountName, ((.status.conditions // []) | map(.type + "/" + .reason) | join(","))] | @tsv'
CMD
run <<'CMD'
kubectl get pods payments intruder -n "$NS_PKI" --no-headers | awk '{print $1, $2, $3}'
CMD
kubectl exec payments -n "$NS_PKI" -c app -- cat /var/run/identity/credentialbundle.pem > payments-bundle.pem 2>/dev/null
kubectl exec payments -n "$NS_PKI" -c app -- cat /var/run/identity/ca.pem > payments-ca.pem 2>/dev/null
awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' payments-bundle.pem > payments-chain.pem
run <<'CMD'
grep -c 'BEGIN CERTIFICATE' payments-chain.pem
CMD
run <<'CMD'
openssl x509 -in payments-chain.pem -noout -issuer -dates -ext subjectAltName,extendedKeyUsage
CMD
run <<'CMD'
openssl verify -CAfile payments-ca.pem -untrusted payments-chain.pem payments-chain.pem
CMD
S1=$(openssl x509 -in payments-chain.pem -noout -serial 2>/dev/null)
echo '## step 4: the kubelet files a second request when beginRefreshAt passes, and the file in the Pod changes'
S2=
# The kube-apiserver rejects a beginRefreshAt that is less than 10 minutes
# after notBefore, so the signer asks for a refresh after 11 minutes and this
# step waits for it (up to about 17 minutes).
for i in $(seq 1 100); do
  kubectl exec payments -n "$NS_PKI" -c app -- cat /var/run/identity/credentialbundle.pem 2>/dev/null | awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' > payments-chain2.pem
  S2=$(openssl x509 -in payments-chain2.pem -noout -serial 2>/dev/null)
  [ -n "$S2" ] && [ "$S2" != "$S1" ] && break
  sleep 10
done
head -5 pcr-signer.err >&2 2>/dev/null
run <<'CMD'
kubectl get podcertificaterequests -n "$NS_PKI" -o json | jq -r '.items[] | select(.spec.podName=="payments") | [.metadata.name, .status.conditions[0].type, .status.notBefore, .status.beginRefreshAt] | @tsv' | sed -E 's/payments-[a-z0-9]+/payments-<id>/'
CMD
if [ -n "$S2" ] && [ "$S2" != "$S1" ]; then echo "serial changed inside the running Pod: yes"; else echo "serial changed inside the running Pod: no"; fi
echo
rm -f pcr.run; kill "$SIGNER_PID" 2>/dev/null; wait "$SIGNER_PID" 2>/dev/null
expect "part 5: the payments Pod holds a certificate that verifies" openssl verify -CAfile payments-ca.pem -untrusted payments-chain.pem payments-chain.pem
expect "part 5: the intruder request was denied" sh -c "kubectl get podcertificaterequests -n $NS_PKI -o json | jq -e '.items[] | select(.spec.podName==\"intruder\") | .status.conditions[] | select(.type==\"Denied\")'"
expect "part 5: the certificate in the running Pod was replaced" test -n "$S2" -a "$S2" != "$S1"
sum "part 5: PodCertificateRequest signer ($((SECONDS - t5)) s)"
diag "after part 5"
fi

# ---------------------------------------------------------------------------
if part_on 6; then
t6=$SECONDS
echo '## part 6: SPIRE, from the project'"'"'s hardened chart'
echo '## step 1: the charts, checked against the digests in the repository index'
run <<'CMD'
pull_repo spire-crds "$SPIRE_CRDS_VERSION" "$SPIRE_CRDS_SHA256"
CMD
chart_gate "charts/spire-crds-$SPIRE_CRDS_VERSION.tgz"
run <<'CMD'
pull_repo spire "$SPIRE_CHART_VERSION" "$SPIRE_CHART_SHA256"
CMD
chart_gate "charts/spire-$SPIRE_CHART_VERSION.tgz"
cat > spire-values.yaml <<YAML
global:
  spire:
    clusterName: lab
    trustDomain: $TD
    caSubject:
      country: XX
      organization: p11-12 lab
      commonName: $TD
    recommendations:
      enabled: true
    namespaces:
      server:
        name: $NS_SPS
      system:
        name: $NS_SPY
    tools:
      kubectl:
        tag: "v1.35.0@sha256:0bb95b2a450875fc8ceaea2f9987a99fe27c228846e2e00b93b65ebb0d59034e"
spire-server:
  image:
    tag: "1.16.0@sha256:ff546f4c62dafc479a0cd79eae9a7b6df2975754d75efd31706098e0d7548837"
  persistence:
    type: emptyDir
  controllerManager:
    image:
      tag: "0.8.1@sha256:4d2e7d0f46535190a0fb6b276db44b8b3fd9376b9f42e58c643ba407a3e5e15e"
    identities:
      clusterSPIFFEIDs:
        default:
          enabled: false
spire-agent:
  image:
    tag: "1.16.0@sha256:ab3a8ce70435374cc5d84c81eabf0278dc046ddbc0a736d59694ba9e5975b1b6"
spiffe-csi-driver:
  image:
    tag: "0.4.0@sha256:c8852e1fd48421aae805847abb083abf50e709bce373476ef1bb86e6039f73a4"
  nodeDriverRegistrar:
    image:
      tag: "v2.18.0@sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0"
spiffe-oidc-discovery-provider:
  enabled: false
YAML
echo '## step 2: install the CRDs, then SPIRE'
run <<'CMD'
helm install spire-crds "charts/spire-crds-$SPIRE_CRDS_VERSION.tgz" -n "$NS_SPS" 2>&1 | grep -E '^(NAME|STATUS|REVISION):'
CMD
run <<'CMD'
helm install spire "charts/spire-$SPIRE_CHART_VERSION.tgz" -n "$NS_SPS" -f spire-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION):|would violate' | sed -E 's/^I[0-9]+ [0-9:.]+ +[0-9]+ warnings.go:[0-9]+\] "Warning: /Warning: /; s/\\"/"/g' | cut -c1-230
CMD
run <<'CMD'
kubectl get pods -n "$NS_SPS" --no-headers | awk '{print $1, $2, $3}'
CMD
run <<'CMD'
kubectl get pods -n "$NS_SPY" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{5}$/-<id>/'
CMD
run <<'CMD'
kubectl get ns "$NS_SPS" "$NS_SPY" -L pod-security.kubernetes.io/enforce --no-headers | awk '{print $1, $NF}'
CMD
diag "after SPIRE install"

echo '## step 3: the server attested the node: one agent, with a SPIFFE ID of its own'
run <<'CMD'
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server agent list -socketPath /tmp/spire-server/private/api.sock | sed -E 's#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/^Serial number.*//; /^$/d'
CMD

echo '## step 4: a ClusterSPIFFEID selects the workload; the controller manager writes the registration entry'
cat > spire-id.yaml <<YAML
apiVersion: spire.spiffe.io/v1alpha1
kind: ClusterSPIFFEID
metadata:
  name: p11-12-payments
spec:
  className: p11-12-spire-server-spire
  spiffeIDTemplate: "spiffe://{{ .TrustDomain }}/ns/{{ .PodMeta.Namespace }}/sa/{{ .PodSpec.ServiceAccountName }}"
  podSelector:
    matchLabels:
      p11-12/identity: payments
  namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: p11-12-pki
  ttl: 10m
  jwtTtl: 5m
YAML
run <<'CMD'
kubectl apply -f spire-id.yaml
CMD
cat > spire-workload.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: spire-payments
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: spire-payments
  namespace: p11-12-pki
  labels:
    p11-12/identity: payments
spec:
  serviceAccountName: spire-payments
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: cli
      image: $SPIRE_AGENT_IMG  # spire-agent 1.16.0, used here as a Workload API client
      command: ["/opt/spire/bin/spire-agent", "api", "watch", "-socketPath", "/spiffe-workload-api/spire-agent.sock"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          memory: 64Mi
      volumeMounts:
        - name: spiffe-workload-api
          mountPath: /spiffe-workload-api
          readOnly: true
        - name: svid
          mountPath: /svid
        - name: tmp
          mountPath: /tmp
    - name: sh
      image: $BB  # busybox, as in lab 05.01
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
      volumeMounts:
        - name: svid
          mountPath: /svid
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: spiffe-workload-api
      csi:
        driver: csi.spiffe.io
        readOnly: true
    - name: svid
      emptyDir: {}
    - name: tmp
      emptyDir: {}
YAML
run <<'CMD'
kubectl apply -f spire-workload.yaml
CMD
kubectl wait --for=condition=Ready pod/spire-payments -n "$NS_PKI" --timeout=120s >/dev/null 2>&1
for i in $(seq 1 45); do
  kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock -spiffeID "spiffe://$TD/ns/$NS_PKI/sa/spire-payments" 2>/dev/null | grep -q 'Entry ID' && break
  sleep 2
done
{ echo "[spire] controller manager log"; kubectl logs -n "$NS_SPS" spire-server-0 -c spire-controller-manager --tail=20; echo "[spire] clusterspiffeid status"; kubectl get clusterspiffeid p11-12-payments -o jsonpath='{.status}'; echo; echo "[spire] agent log"; kubectl logs -n "$NS_SPY" -l app.kubernetes.io/name=agent --tail=15; } >&2 2>/dev/null
run <<'CMD'
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock -spiffeID "spiffe://$TD/ns/$NS_PKI/sa/spire-payments" | sed -E 's/^(Entry ID +:).*/\1 <id>/; s#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/(k8s:pod-uid:).*/\1<uid>/; s/(k8s:pod-name:).*/\1<pod>/; s/(k8s:node-name:).*/\1<node>/; /^Revision|^Hint|^Admin|^Downstream|^Expiration/d'
CMD

# The agent learns about a new entry at its next sync, a few seconds after the
# controller manager wrote it, so ask until the Workload API answers.
for i in $(seq 1 45); do
  kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api fetch x509 -silent -socketPath /spiffe-workload-api/spire-agent.sock >/dev/null 2>&1 && break
  sleep 2
done
echo '## step 5: the workload fetches its X509-SVID from the Workload API and the lab reads it'
run <<'CMD'
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api fetch x509 -socketPath /spiffe-workload-api/spire-agent.sock -write /svid | sed -E 's/^(Received) [0-9]+ .*/\1 <n> svid after <t>/'
CMD
kubectl exec -n "$NS_PKI" spire-payments -c sh -- cat /svid/svid.0.pem > spire-svid.pem 2>/dev/null
kubectl exec -n "$NS_PKI" spire-payments -c sh -- cat /svid/bundle.0.pem > spire-bundle.pem 2>/dev/null
run <<'CMD'
openssl x509 -in spire-svid.pem -noout -issuer -dates -ext subjectAltName,keyUsage,extendedKeyUsage
CMD
run <<'CMD'
openssl verify -CAfile spire-bundle.pem spire-svid.pem
CMD

echo '## step 6: the same workload asks for a JWT-SVID; the lab reads the claims and validates the token'
JWT=$(kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api fetch jwt -audience p11-12-demo -socketPath /spiffe-workload-api/spire-agent.sock 2>/dev/null | awk '/^token\(/ {getline; gsub(/[ \t\r]/, ""); print; exit}')
export JWT
run <<'CMD'
b64url_decode "$(echo "$JWT" | cut -d. -f1)" | jq -c '{alg, typ}'
CMD
run <<'CMD'
b64url_decode "$(echo "$JWT" | cut -d. -f2)" | jq -c '{sub, aud, lifetime_seconds: (.exp - .iat)}'
CMD
run <<'CMD'
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api validate jwt -audience p11-12-demo -svid "$JWT" -socketPath /spiffe-workload-api/spire-agent.sock | head -1
CMD
echo '## step 6b: deliberate: the same token presented to a service that expects another audience'
run <<'CMD'
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api validate jwt -audience p11-12-other -svid "$JWT" -socketPath /spiffe-workload-api/spire-agent.sock 2>&1 | sed -E 's/(token|svid)[^ ]*eyJ[^ ]*/\1 <redacted>/' | head -2
CMD
expect "part 6: the X509-SVID verifies against the trust bundle" openssl verify -CAfile spire-bundle.pem spire-svid.pem
expect "part 6: a JWT-SVID was issued" test -n "$JWT"
sum "part 6: SPIRE ($((SECONDS - t6)) s)"
diag "after part 6"
fi

# ---------------------------------------------------------------------------
if part_on 7; then
t7=$SECONDS
echo '## part 7: an SVID inside an Istio ambient mesh whose CA is cert-manager'
echo '## step 1: the mesh intermediate becomes an Issuer in istio-system, and istio-csr gets the root'
quiet <<'CMD'
kubectl create secret tls istio-ca -n "$NS_ISTIO" --cert=int-mesh.crt --key=int-mesh.key
CMD
quiet <<'CMD'
kubectl create secret generic istio-root-ca -n "$NS_CM" --from-file=ca.pem=root.crt
CMD
cat > istio-issuer.yaml <<'YAML'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: istio-ca
  namespace: istio-system
spec:
  ca:
    secretName: istio-ca
YAML
run <<'CMD'
kubectl apply -f istio-issuer.yaml
CMD
run <<'CMD'
pull_oci oci://quay.io/jetstack/charts/cert-manager-istio-csr "$CSR_CHART_VERSION" "$CSR_CHART_DIGEST"
CMD
chart_gate "charts/cert-manager-istio-csr-$CSR_CHART_VERSION.tgz"
cat > istio-csr-values.yaml <<'YAML'
image:
  digest: sha256:633ed3cb53cb5ee9b82e0e19285921ee2c00fed9a8645a2605faf5aa25b844b3  # cert-manager-istio-csr v0.20.0
app:
  tls:
    trustDomain: cluster.local
    rootCAFile: /var/run/secrets/istio-csr/ca.pem
    certificateDNSNames:
      - cert-manager-istio-csr.p11-12-cert-manager.svc
  certmanager:
    namespace: istio-system
    preserveCertificateRequests: true
    issuer:
      name: istio-ca
      kind: Issuer
      group: cert-manager.io
  server:
    caTrustedNodeAccounts: istio-system/ztunnel
volumes:
  - name: root-ca
    secret:
      secretName: istio-root-ca
volumeMounts:
  - name: root-ca
    mountPath: /var/run/secrets/istio-csr
YAML
run <<'CMD'
helm install cert-manager-istio-csr "charts/cert-manager-istio-csr-$CSR_CHART_VERSION.tgz" -n "$NS_CM" -f istio-csr-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION):'
CMD
run <<'CMD'
kubectl get certificate -n "$NS_ISTIO" --no-headers | awk '{print $1, $2}'
CMD
diag "after istio-csr"

echo '## step 2: install Istio ambient with istioctl; istiod stops being a CA, and both istiod and ztunnel ask istio-csr'
cat > istio-op.yaml <<'YAML'
apiVersion: install.istio.io/v1
kind: IstioOperator
metadata:
  namespace: istio-system
spec:
  profile: ambient
  meshConfig:
    trustDomain: cluster.local
  values:
    global:
      variant: ""
      caAddress: cert-manager-istio-csr.p11-12-cert-manager.svc:443
    pilot:
      tag: "1.32.1-distroless@sha256:15caa91e49ec980a1af89548969ca910463b4741a8877577eb4505e431dd03a5"
    cni:
      tag: "1.32.1-distroless@sha256:ffe623c9d4742a4694fa248b03341f533ad9e038debe78e289213d1bcbe9cd3a"
    ztunnel:
      tag: "1.32.1-distroless@sha256:9a372db65e04b6c864673db960f43855c18556aa662f88011dd04a99af63749e"
  components:
    pilot:
      k8s:
        env:
          - name: ENABLE_CA_SERVER
            value: "false"
YAML
run <<'CMD'
istioctl install -y -f istio-op.yaml --readiness-timeout 6m 2>&1 | sed 's/[^[:print:]]//g' | sed -E 's/^ *//' | grep -E 'installed|Installation complete|Error|error' | head -12
CMD
run <<'CMD'
kubectl get pods -n "$NS_ISTIO" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{8,10}-[a-z0-9]{5}$/-<id>/; s/-[a-z0-9]{5}$/-<id>/'
CMD
diag "after istio install"

echo '## step 3: two Pods in the enrolled namespace, strict mTLS, and an outsider'
mesh_pod() { # name command namespace
  cat <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: $1
  namespace: $3
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $3
  labels:
    app.kubernetes.io/name: $1
spec:
  serviceAccountName: $1
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BB  # busybox, as in lab 05.01
      command: $2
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
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
}
{
  mesh_pod echo '["sh", "-c", "mkdir -p /tmp/www && echo ok > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]' p11-12-mesh
  echo '---'
  mesh_pod client '["sleep", "3600"]' p11-12-mesh
  echo '---'
  mesh_pod outsider '["sleep", "3600"]' p11-12-pki
  echo '---'
  cat <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: echo
  namespace: p11-12-mesh
spec:
  selector:
    app.kubernetes.io/name: echo
  ports:
    - name: http
      port: 8080
      targetPort: 8080
---
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: strict
  namespace: p11-12-mesh
spec:
  mtls:
    mode: STRICT
YAML
} > mesh-workloads.yaml
run <<'CMD'
kubectl apply -f mesh-workloads.yaml
CMD
kubectl wait --for=condition=Ready pod/echo pod/client -n "$NS_MESH" --timeout=120s >/dev/null 2>&1
kubectl wait --for=condition=Ready pod/outsider -n "$NS_PKI" --timeout=120s >/dev/null 2>&1
run <<'CMD'
kubectl exec -n "$NS_MESH" client -- wget -q -O- -T 10 http://echo.p11-12-mesh.svc:8080/
CMD
echo '## step 3b: deliberate: a Pod outside the mesh sends plaintext to the same Service'
run <<'CMD'
kubectl exec -n "$NS_PKI" outsider -- wget -q -O- -T 8 http://echo.p11-12-mesh.svc:8080/ 2>&1 | head -2; echo "exit=${PIPESTATUS[0]}"
CMD

echo '## step 4: the SVIDs the node proxy holds, listed by istioctl and read from its admin endpoint'
ZT=$(kubectl get pods -n "$NS_ISTIO" -l app=ztunnel -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
export ZT
run <<'CMD'
istioctl ztunnel-config certificates "$ZT.istio-system" 2>&1 | grep -E 'CERTIFICATE|sa/client'
CMD
kubectl port-forward -n "$NS_ISTIO" "pod/$ZT" 15000:15000 >/dev/null 2>&1 &
PF_PID=$!
sleep 4
curl -s --max-time 10 localhost:15000/config_dump > ztunnel-dump.json 2>/dev/null
kill "$PF_PID" 2>/dev/null
run <<'CMD'
jq -c '.certificates[] | select(.identity | test("sa/client$")) | {identity, state, chain_length: (.certChain | length), leaf_valid_seconds: ((.certChain[0].expirationTime | fromdate) - (.certChain[0].validFrom | fromdate))}' ztunnel-dump.json
CMD
# ztunnel does not expose the PEM. The leaf it holds was issued by cert-manager,
# and istio-csr was asked to keep the CertificateRequests, so the lab finds the
# one whose serial number is the serial that ztunnel reports.
ZSERIAL_DEC=$(jq -r '.certificates[] | select(.identity | test("sa/client$")) | .certChain[0].serialNumber' ztunnel-dump.json 2>/dev/null | head -1)
ZSERIAL_HEX=$(/usr/bin/env python3 -c "print('%X' % int('$ZSERIAL_DEC'))" 2>/dev/null)
export ZSERIAL_HEX
kubectl get certificaterequest -n "$NS_ISTIO" -o json | jq -r '.items[] | select(.status.certificate != null) | .status.certificate' > crs.b64
n=0
while read -r line; do
  n=$((n + 1)); echo "$line" | base64 -d > "cr-$n.pem" 2>/dev/null
  if [ "$(openssl x509 -in "cr-$n.pem" -noout -serial 2>/dev/null | cut -d= -f2 | tr 'a-f' 'A-F')" = "$ZSERIAL_HEX" ]; then cp "cr-$n.pem" mesh-svid.pem; fi
done < crs.b64
dbg "ztunnel serial $ZSERIAL_HEX; CertificateRequests with a certificate: $n; matched: $(test -s mesh-svid.pem && echo yes || echo no)"
run <<'CMD'
echo "ztunnel serial: $ZSERIAL_HEX"; openssl x509 -in mesh-svid.pem -noout -serial | sed 's/^serial=/cert-manager serial: /'
CMD
run <<'CMD'
openssl x509 -in mesh-svid.pem -noout -issuer -dates -ext subjectAltName,extendedKeyUsage
CMD
run <<'CMD'
openssl verify -CAfile root.crt -untrusted mesh-svid.pem mesh-svid.pem
CMD

echo '## step 5: the identities ztunnel logged for the successful request'
run <<'CMD'
kubectl logs -n "$NS_ISTIO" "$ZT" --tail=-1 | grep -E 'src.identity|dst.identity' | grep -oE 'src\.identity="[^"]+"|dst\.identity="[^"]+"' | grep 'p11-12-mesh' | sort -u
CMD
expect "part 7: the SVID ztunnel holds is a cert-manager certificate that verifies against the root" openssl verify -CAfile root.crt -untrusted mesh-svid.pem mesh-svid.pem
sum "part 7: istio-csr and the mesh SVID ($((SECONDS - t7)) s)"
diag "after part 7"
fi

# ---------------------------------------------------------------------------
if part_on 8; then
t8=$SECONDS
echo '## part 8: an inventory of the non-human identities this lab created'
echo '## step 1: ServiceAccounts per namespace, and the legacy token Secrets that should not exist'
run <<'CMD'
kubectl get serviceaccounts -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | .metadata.namespace' | sort | uniq -c
CMD
run <<'CMD'
kubectl get secrets -A -o json | jq '[.items[] | select(.type == "kubernetes.io/service-account-token")] | length'
CMD
echo '## step 2: ServiceAccounts bound cluster-wide to a role that reads Secrets or uses a wildcard verb'
kubectl get clusterrolebindings -o json > crb.json
kubectl get clusterroles -o json > cr.json
cat > inventory.jq <<'JQ'
($cr[0].items | map({(.metadata.name): .rules}) | add) as $roles
| [ .items[] | . as $b | ($b.subjects // [])[] | select(.kind == "ServiceAccount")
    | select(.namespace | test("^p11-12-|^istio-system$"))
    | { sa: (.namespace + "/" + .name), role: $b.roleRef.name,
        flags: ( ($roles[$b.roleRef.name] // [])
          | map( ( if ((.resources // []) | index("secrets")) and ((.verbs // []) | map(select(. == "get" or . == "list" or . == "watch" or . == "*")) | length > 0) then "reads-secrets" else empty end ),
                 ( if ((.verbs // []) | index("*")) then "wildcard-verb" else empty end ),
                 ( if ((.verbs // []) | map(select(. == "escalate" or . == "bind" or . == "impersonate")) | length > 0) then "privilege-verb" else empty end ) )
          | unique | join(",") ) } ]
| map(select(.flags != "")) | sort_by(.sa) | .[] | [.sa, .role, .flags] | @tsv
JQ
run <<'CMD'
jq -r --slurpfile cr cr.json -f inventory.jq crb.json | sort -u
CMD
echo '## step 3: projected ServiceAccount tokens in the lab namespaces, by audience'
run <<'CMD'
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | .metadata.namespace as $ns | .spec.volumes[]? | .projected.sources[]? | select(.serviceAccountToken) | [$ns, .serviceAccountToken.audience // "api-server default", (.serviceAccountToken.expirationSeconds | tostring)] | @tsv' | sort | uniq -c
CMD
echo '## step 4: ServiceAccounts no Pod uses, and a count by who made them'
run <<'CMD'
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | "\(.metadata.namespace)/\(.spec.serviceAccountName)"' | sort -u > used-sa.txt; kubectl get serviceaccounts -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | select(.metadata.name != "default") | "\(.metadata.namespace)/\(.metadata.name)"' | sort -u > all-sa.txt; comm -13 used-sa.txt all-sa.txt
CMD
run <<'CMD'
for k in clusterspiffeid podcertificaterequests; do echo "$k $(kubectl get $k -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"; done
CMD
sum "part 8: non-human identity inventory ($((SECONDS - t8)) s)"
fi

echo '## done: cleanup runs on exit'
sum "checks failed: $FAILS"
[ "$FAILS" = 0 ] && exit 0 || exit 1
