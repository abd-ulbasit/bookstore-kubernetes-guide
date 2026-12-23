#!/usr/bin/env bash
# Chapter 10.11: GKE operations for engineers who know EKS, the parts that run
# offline. Tier A (kind). No GKE cluster is created or reached.
#
# What it shows.
#   Part A (no cluster): the guide's GKE Terraform root, examples/gke/terraform,
#   under "terraform test" with a mock "google" provider (nine runs, all passing),
#   then a planted regression the tests catch (deliberate), then a value a mock
#   cannot judge (deliberate), then Trivy's findings for the root, with and
#   without private nodes.
#   Part B (one kind node with Cilium): a ValidatingAdmissionPolicy that
#   approximates five of the rules in Google's Autopilot security page, labelled
#   an approximation, refusing a privileged workload, host namespaces, a host
#   port, a hostPath and NET_ADMIN with its message; then Cilium's Gateway API
#   controller serving an HTTPRoute (the portable half of GKE's Gateway), and
#   Hubble verdicts for one allowed and one denied flow (the kind of record that
#   GKE Dataplane V2 network policy logging writes), read through Hubble relay.
#
# What it creates. Its own kind cluster p10-11-c (one control-plane node, no
# default CNI, kube-proxy off) in its own kubeconfig file, so no other cluster of
# yours is touched. It refuses to run if a cluster of that name exists, and it
# checks that the kubectl context starts with kind-. The API server uses the
# PodSecurity admission config of examples/security-lab/kind/
# cluster-restricted-default.yaml, and etcd has --unsafe-no-fsync: the cluster is
# disposable and a runner's disk is not the point of the lab. Workloads run in
# p10-11-web (labelled restricted, with the baseline fields and a default-deny
# ingress NetworkPolicy); p10-11-ap holds only server dry runs. Cilium installs
# into kube-system, which the cluster's default exempts, as 02.07 and 12.10 do.
# Cluster-scoped objects it adds are the Gateway API CRDs, one policy and one
# binding, one Cilium IP pool; the cluster's deletion removes them. Nothing
# reaches a cloud: the only outbound calls are the downloads below and the
# images of the pinned tools.
#
# The client Pods use the absolute name with a trailing dot, because curl's musl
# resolver can stop at the runner's search domain (see .github/scripts/lab-runner/dns-check.sh).
#
# Part A downloads the "google" provider (version and hashes pinned by the root's
# own .terraform.lock.hcl, read-only: a different hash stops the run). Trivy runs
# with --skip-check-update, so it uses the checks embedded in its binary.
#
# Which root. The recorded steps 2 to 7 are about the root as it was at
# GKE_COMMIT below, so Part A reads it from git history, not from the working
# tree. The root has since changed; labs/10-11-scan-fix.sh records that change.
# Without that commit here (a shallow checkout, or a copy without .git), the
# script makes a blobless clone of the public repository in its work directory.
#
# Tools. Each is downloaded here at a pinned release and checked against the
# SHA-256 the release publishes (Cilium's chart against the digest in its
# repository index, the Gateway API bundle against the digest GitHub's release
# page shows for the asset). Third-party images are pinned by digest. Cilium's chart
# pins its own images by digest.
#
# Deliberate steps are labelled "deliberate": a regression that must fail a
# test, a value a mock must accept, requests that must be refused or dropped.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
# The output of the latest command is kept in $LAST, for the checks that follow it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >"$LAST" 2>&1; cat "$LAST"; echo; }

SUMMARY=${LAB_SUMMARY:-/dev/null}
fails=0
# check DESCRIPTION COMMAND...: record one result line, count a failure.
check() {
  local desc=$1; shift
  if "$@"; then echo "check ok: $desc"; echo "ok: $desc" >>"$SUMMARY"
  else echo "CHECK FAILED: $desc"; echo "FAILED: $desc" >>"$SUMMARY"; fails=$((fails + 1)); fi
  echo
}

KIND_V=v0.33.0 HELM_V=v3.22.1 KUBECTL_V=v1.37.2 TF_V=1.17.3 TRIVY_V=0.76.1
CILIUM_V=1.20.6 GWAPI_V=v1.6.3 HUBBLE_V=v1.20.6
NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
AGN=registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
CURL=curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777 # 8.22.0
CC=p10-11-c
NS=p10-11-web

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
GKE_COMMIT=9fd08a7559607c80f0b4c6b6a3464e1265bfc5de
[ -f "$PSA" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq unzip tar git; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qE "^$CC-control-plane\$"; then
  echo "refusing to run: a kind cluster named $CC already exists; delete it first" >&2
  exit 2
fi

work=$(mktemp -d) && cd "$work" || exit 1
LAST="$work/last.txt"; : >"$LAST"
mkdir bin
export KUBECONFIG="$work/kubeconfig" TF_IN_AUTOMATION=1 TF_INPUT=0 TRIVY_CACHE_DIR="$work/trivy-cache"
export PATH="$work/bin:$PATH"
made=0 pf="" sampler=""
cleanup() {
  [ -n "$pf" ] && kill "$pf" >/dev/null 2>&1
  [ -n "$sampler" ] && kill "$sampler" >/dev/null 2>&1
  [ "$made" = 1 ] && kind delete cluster --name "$CC" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# The GKE root of the recorded run, from history (see "Which root" above).
HIST=$REPO
if ! git -C "$REPO" cat-file -e "$GKE_COMMIT^{commit}" 2>/dev/null; then
  HIST=$work/history
  git clone -q --filter=blob:none --no-checkout \
    https://github.com/abd-ulbasit/bookstore-kubernetes-guide.git "$HIST" >/dev/null 2>&1 \
    || { echo "no git history here and the clone of the public repository failed" >&2; exit 2; }
fi
mkdir old
git -C "$HIST" archive "$GKE_COMMIT" full-guide/examples/gke/terraform | tar -x -C old
GKE=$work/old/full-guide/examples/gke/terraform
[ -f "$GKE/main.tf" ] && [ -f "$GKE/tests/gke.tftest.hcl" ] || { echo "could not read the GKE root at $GKE_COMMIT" >&2; exit 2; }

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)
    KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
    TF_PLAT=linux_amd64 TF_SHA=c020da3e2b9e6ab1484119034bfe4233aa2b1669fc10e2455edded020ccd0510
    TV_PLAT=Linux-64bit TV_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
    HB_SHA=58859137eee2064053d4d24adb73b16093f09c605ce9460f065b734bfe79aca2 ;;
  linux-arm64)
    KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 HELM_SHA=4c29e286b279d170fa048ddfc3e4e83dcd069ca9c52102766ba672d7149e694d KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509
    TF_PLAT=linux_arm64 TF_SHA=f776c79bfd8ab9c2ddef36a2a2c27b8b44f9cd0ab56f7e6ce1e39e5884a985db
    TV_PLAT=Linux-ARM64 TV_SHA=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f
    HB_SHA=c4ba7cf8b8b8f35eca65cdd105db191695a8c34c733a46e141196eddfc94e184 ;;
  darwin-arm64)
    KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581
    TF_PLAT=darwin_arm64 TF_SHA=1ec818694f4905a016f34daf131ea6e8a058d1c8fb031eca3b63a19d1f22d184
    TV_PLAT=macOS-ARM64 TV_SHA=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5
    HB_SHA=7cb9c0df0a9bd8703f6f3bbcfde6f4ab44cc88c2d005110de5d1d5202093486b ;;
  *) echo "no pinned downloads for $os-$arch (Linux amd64 or arm64, or macOS on Apple silicon)" >&2; exit 2 ;;
esac
CILIUM_SHA=f7039072dc5b78e038aa6327deb37f6e74f9a0a659b9a2113e9616aab750d46a
GWAPI_SHA=356c2b8e286a964dc20995435659ad1095386329974793af10bbfe3eff977fe5

# get NAME URL PIN PUBLISHED_URL PUBLISHED_FILENAME DEST: download, then require
# the file to match the pin and the pin to match the checksum the release
# publishes. PUBLISHED_FILENAME picks a line of a multi-file checksum list; empty
# means the first field of the first line. Any failure ends the run, before the
# file is used, and removes it.
get() {
  curl -fsSL --retry 3 -o "$6" "$2" || { echo "$1: download failed"; rm -f "$6"; exit 2; }
  local got pub
  got=$(sha256_of "$6")
  if [ -n "$5" ]; then pub=$(curl -fsSL --retry 3 "$4" | grep -E "[ *]$5\$" | head -1 | cut -d' ' -f1)
  else pub=$(curl -fsSL --retry 3 "$4" | head -1 | cut -d' ' -f1); fi
  if [ "$got" = "$3" ] && [ "$pub" = "$3" ]; then echo "$1: sha256 ${3:0:16}... matches the pin and the published file"
  else echo "$1: CHECKSUM MISMATCH (file ${got:0:16}, pin ${3:0:16}, published ${pub:0:16})"; rm -f "$6"; exit 2; fi
}

echo '## step 1: the tools, each at a pinned release and checked against a published SHA-256'
mkdir dl
get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" "" bin/kind
get "helm $HELM_V" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz" "$HELM_SHA" "https://get.helm.sh/helm-$HELM_V-$os-$arch.tar.gz.sha256sum" "" dl/helm.tgz
get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" "" bin/kubectl
get "terraform $TF_V" "https://releases.hashicorp.com/terraform/$TF_V/terraform_${TF_V}_$TF_PLAT.zip" "$TF_SHA" "https://releases.hashicorp.com/terraform/$TF_V/terraform_${TF_V}_SHA256SUMS" "terraform_${TF_V}_$TF_PLAT.zip" dl/tf.zip
get "trivy $TRIVY_V" "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_$TV_PLAT.tar.gz" "$TV_SHA" "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_checksums.txt" "trivy_${TRIVY_V}_$TV_PLAT.tar.gz" dl/trivy.tgz
get "hubble $HUBBLE_V" "https://github.com/cilium/hubble/releases/download/$HUBBLE_V/hubble-$os-$arch.tar.gz" "$HB_SHA" "https://github.com/cilium/hubble/releases/download/$HUBBLE_V/hubble-$os-$arch.tar.gz.sha256sum" "" dl/hubble.tgz
# The Gateway API bundle has no checksum file: the published value is the digest
# GitHub's release page shows for the asset (the API answers 403 to an unauthenticated
# runner). An unreadable or different digest ends the run.
curl -fsSL --retry 3 -o dl/gwapi.yaml "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GWAPI_V/standard-install.yaml" || { echo "Gateway API bundle: download failed"; exit 2; }
gw_pub=$(curl -fsSL --retry 3 "https://github.com/kubernetes-sigs/gateway-api/releases/expanded_assets/$GWAPI_V" | tr '\n' ' ' | sed "s#.*releases/download/$GWAPI_V/standard-install.yaml##" | grep -o 'sha256:[0-9a-f]\{64\}' | head -1 | sed 's/^sha256://')
if [ "$(sha256_of dl/gwapi.yaml)" = "$GWAPI_SHA" ] && [ "$gw_pub" = "$GWAPI_SHA" ]; then echo "Gateway API $GWAPI_V standard-install.yaml: sha256 ${GWAPI_SHA:0:16}... matches the pin and the digest on the release page"
else echo "Gateway API bundle: CHECKSUM MISMATCH"; rm -f dl/gwapi.yaml; exit 2; fi
# Cilium's chart has no checksum file: its digest is the one in the repository index.
curl -fsSL --retry 3 -o dl/cilium.tgz "https://helm.cilium.io/cilium-$CILIUM_V.tgz" || { echo "cilium chart: download failed"; exit 2; }
idx=$(curl -fsSL --retry 3 https://helm.cilium.io/index.yaml | awk '/^  - annotations:/{blk=""} {blk=blk"\n"$0} /^    version: '"$CILIUM_V"'$/{print blk}' | grep -m1 '^    digest: ' | awk '{print $2}')
if [ "$(sha256_of dl/cilium.tgz)" = "$CILIUM_SHA" ] && [ "$idx" = "$CILIUM_SHA" ]; then echo "cilium chart $CILIUM_V: sha256 ${CILIUM_SHA:0:16}... matches the pin and the digest in the repository index"
else echo "cilium chart: CHECKSUM MISMATCH"; rm -f dl/cilium.tgz; exit 2; fi
tar -xzf dl/helm.tgz -C dl "$os-$arch/helm" && mv "dl/$os-$arch/helm" bin/helm
unzip -oq dl/tf.zip terraform -d bin
tar -xzf dl/trivy.tgz -C bin trivy
tar -xzf dl/hubble.tgz -C bin hubble
chmod +x bin/*
echo
run <<'CMD'
kind version; helm version --short; kubectl version --client | head -1; terraform version | head -1; trivy --version | head -1; hubble version 2>&1 | head -1
CMD

##############################################################################
echo '## part A: the guide'"'"'s GKE Terraform under terraform test, with a mock google provider'
echo '## step 2: copy the root, install the provider the lock file pins, read-only'
cp -R "$GKE" tfroot && rm -rf tfroot/.terraform
cp -R "$GKE" tfscan && rm -rf tfscan/.terraform
run <<'CMD'
ls tfroot tfroot/tests | tr '\n' ' '; echo
grep -A2 'provider "registry.terraform.io/hashicorp/google"' tfroot/.terraform.lock.hcl | head -3
(cd tfroot && terraform init -input=false -no-color -lockfile=readonly 2>&1 | grep -E 'Installing|Installed|Terraform has been')
CMD
find tfroot/.terraform/providers -name 'terraform-provider-google_v6.50.0*' 2>/dev/null | grep -q . || { echo "the google provider 6.50.0 is not installed: init refused (a hash differs from the lock file?)" >&2; exit 2; }

echo '## step 3: terraform test, nine runs against the mock provider'
run <<'CMD'
(cd tfroot && terraform test -no-color 2>&1); echo "exit=$?"
CMD
check "all nine runs pass against the mock provider" grep -q 'Success! 9 passed, 0 failed' "$LAST"

echo '## step 4 (deliberate): a planted regression, system:unauthenticated bindings switched on'
mkdir tfbad && cp tfroot/*.tf tfroot/.terraform.lock.hcl tfbad/ && cp -R tfroot/tests tfroot/.terraform tfbad/
sed -i.bak 's/enable_insecure_binding_system_unauthenticated = false/enable_insecure_binding_system_unauthenticated = true/' tfbad/main.tf && rm tfbad/main.tf.bak
(cd tfbad && terraform init -input=false -lockfile=readonly >/dev/null 2>&1)
run <<'CMD'
diff tfroot/main.tf tfbad/main.tf
(cd tfbad && terraform test -no-color >../bad.txt 2>&1; echo "exit=$?")
head -22 bad.txt
tail -3 bad.txt
CMD
check "the planted regression fails the test" grep -q 'Failure! 8 passed, 1 failed' "$LAST"

echo '## step 5 (deliberate): a value only GKE can judge passes under the mock'
run <<'CMD'
(cd tfroot && terraform test -no-color -var machine_type=not-a-machine-type 2>&1 | tail -3)
CMD
check "the mock accepts a machine type that does not exist" grep -q 'Success! 9 passed' "$LAST"

echo '## step 6: Trivy on the root'
run <<'CMD'
(cd tfscan && trivy config --quiet --skip-check-update --format json . | jq -r '.Results[] | select(.Misconfigurations) | .Misconfigurations[] | "\(.ID) \(.Severity) \(.CauseMetadata.Resource): \(.Title[0:60])"' | sort)
CMD
check "Trivy reports five findings on the default root, among them GCP-0059 (not private)" bash -c "[ \$(grep -c '^GCP-' '$LAST') = 5 ] && grep -q '^GCP-0059 MEDIUM' '$LAST'"

echo '## step 7: the same scan with private_nodes = true'
printf 'project_id       = "example-project"\nauthorized_cidrs = ["203.0.113.7/32"]\nprivate_nodes    = true\n' >private.tfvars
run <<'CMD'
cat private.tfvars
(cd tfscan && trivy config --quiet --skip-check-update --tf-vars ../private.tfvars --format json . | jq -r '.Results[] | select(.Misconfigurations) | .Misconfigurations[] | "\(.ID) \(.Severity) \(.CauseMetadata.Resource): \(.Title[0:60])"' | sort)
CMD
check "private nodes clear GCP-0059 and leave four findings" bash -c "[ \$(grep -c '^GCP-' '$LAST') = 4 ] && ! grep -q '^GCP-0059' '$LAST'"

##############################################################################
echo '## part B: one kind node with Cilium'
echo "## step 8: cluster $CC, no default CNI, kube-proxy off, one node"
cat >kind-$CC.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CC
networking:
  kubeProxyMode: "none"
  disableDefaultCNI: true
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $PSA
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
        apiServer:
          extraArgs:
            - name: admission-control-config-file
              value: /etc/kubernetes/policies/pod-security-admission.yaml
          extraVolumes:
            - name: pod-security-config
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
YAML
made=1
echo "\$ kind create cluster --config kind-$CC.yaml --kubeconfig \"\$KUBECONFIG\""
kind create cluster --config "kind-$CC.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | grep -E 'Creating cluster|Set kubectl context'
case "$(kubectl config current-context)" in kind-*) echo "kubectl context: $(kubectl config current-context)" ;; *) echo "refusing: the kubectl context is not a kind cluster" >&2; exit 2 ;; esac
CP=$CC-control-plane
# Sample the node container's memory every 3 seconds: memory.current minus inactive
# file cache, the number docker stats shows. The peak of it is the lab's footprint.
( while :; do docker exec "$CP" sh -c 'c=$(cat /sys/fs/cgroup/memory.current); i=$(awk "/^inactive_file /{print \$2}" /sys/fs/cgroup/memory.stat); echo $((c - i))' 2>/dev/null; sleep 3; done >"$work/mem.txt" ) &
sampler=$!
echo
run <<'CMD'
kubectl get nodes
CMD

echo '## step 9: the Gateway API CRDs, then Cilium with Hubble relay (started now, awaited in step 11)'
run <<'CMD'
kubectl apply --server-side -f dl/gwapi.yaml | awk '{print $1}' | sed 's/customresourcedefinition.apiextensions.k8s.io\///' | tr '\n' ' '; echo
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='bundle-version: {.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{"\n"}'
CMD
run <<'CMD'
helm template cilium dl/cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set gatewayAPI.enabled=true --set hubble.relay.enabled=true --set operator.replicas=1 --set ipam.mode=kubernetes --set k8sServiceHost=p10-11-c-control-plane --set k8sServicePort=6443 | grep -o 'image: "[^"]*"' | sed 's/@sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/@sha256:\1.../' | sort -u
CMD
run <<'CMD'
helm install cilium dl/cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=p10-11-c-control-plane --set k8sServicePort=6443 --set operator.replicas=1 --set gatewayAPI.enabled=true --set hubble.enabled=true --set hubble.relay.enabled=true --set hubble.ui.enabled=false 2>&1 | head -3
CMD

echo '## step 10: a ValidatingAdmissionPolicy that approximates five Autopilot rules (an approximation)'
cat >ap-policy.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p10-11-ap
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
    p10-11-autopilot-rules: "on"
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: ap, namespace: p10-11-ap}
automountServiceAccountToken: false
---
# APPROXIMATION of five rules of Google's "Autopilot security capabilities" page.
# It is not GKE Warden: it checks fewer fields, and it runs on any cluster.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p10-11-autopilot-approx
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["deployments", "daemonsets", "statefulsets"]
  variables:
    - name: podspec
      expression: "object.kind == 'Pod' ? object.spec : object.spec.template.spec"
    - name: ctrs
      expression: "variables.podspec.containers + (has(variables.podspec.initContainers) ? variables.podspec.initContainers : [])"
    - name: vols
      expression: "has(variables.podspec.volumes) ? variables.podspec.volumes : []"
  validations:
    - expression: "variables.ctrs.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || !c.securityContext.privileged)"
      message: "approximation of an Autopilot rule: privileged containers are not allowed"
    - expression: "!(has(variables.podspec.hostNetwork) && variables.podspec.hostNetwork) && !(has(variables.podspec.hostPID) && variables.podspec.hostPID) && !(has(variables.podspec.hostIPC) && variables.podspec.hostIPC)"
      message: "approximation of an Autopilot rule: host namespaces are not allowed"
    - expression: "variables.ctrs.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort) || p.hostPort == 0))"
      message: "approximation of an Autopilot rule: hostPort is not allowed"
    - expression: "variables.vols.all(v, !has(v.hostPath) || v.hostPath.path.startsWith('/var/log')) && variables.ctrs.all(c, !has(c.volumeMounts) || c.volumeMounts.all(m, !variables.vols.exists(v, v.name == m.name && has(v.hostPath)) || (has(m.readOnly) && m.readOnly)))"
      message: "approximation of an Autopilot rule: hostPath only under /var/log, mounted read-only"
    - expression: "variables.ctrs.all(c, !has(c.securityContext) || !has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || !c.securityContext.capabilities.add.exists(x, x == 'NET_ADMIN' || x == 'ALL'))"
      message: "approximation of an Autopilot rule: NET_ADMIN is not allowed"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p10-11-autopilot-approx
spec:
  policyName: p10-11-autopilot-approx
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        p10-11-autopilot-rules: "on"
YAML
run <<'CMD'
kubectl apply -f ap-policy.yaml
sleep 8
kubectl get validatingadmissionpolicy p10-11-autopilot-approx -o jsonpath='type-check warnings: {.status.typeChecking.expressionWarnings}{"\n"}'
CMD

# One Deployment for the dry runs. Arguments: NAME POD-LEVEL-LINES CONTAINER-LINES
# VOLUMEMOUNT-ITEMS VOLUME-ITEMS CAPABILITIES-TAIL (lines arrive indented).
# The base always carries the /tmp emptyDir and its mount, so it is the full baseline;
# the item arguments are appended to those two lists.
ap_deploy() {
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: p10-11-ap}
spec:
  replicas: 1
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      serviceAccountName: ap
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
$2
      containers:
        - name: app
          image: $AGN
          args: ["netexec", "--http-port=8080", "--udp-port=-1"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]$6}
$3
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
$4
      volumes:
        - {name: tmp, emptyDir: {}}
$5
YAML
}
LOGVOL='        - {name: logs, hostPath: {path: /var/log, type: Directory}}'
ETCVOL='        - {name: etc, hostPath: {path: /etc, type: Directory}}'
echo '## step 10a: a workload that holds the baseline passes the policy'
run <<'CMD'
ap_deploy ok '' '' '' '' '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "a conforming Deployment is admitted" grep -q 'created (server dry run)' "$LAST"
echo '## step 10b (deliberate): a privileged container that keeps allowPrivilegeEscalation: false'
run <<'CMD'
ap_deploy priv '' '            privileged: true' '' '' '' | kubectl apply --dry-run=server -f - 2>&1 | sed -E 's/Invalid value: \{.*\}: /Invalid value: {...}: /'
CMD
check "the API server's own validation refuses privileged with allowPrivilegeEscalation false" grep -q 'cannot set `allowPrivilegeEscalation` to false and `privileged` to true' "$LAST"
echo '## step 10c (deliberate): a privileged container, as a workload that passes the API server'"'"'s validation'
run <<'CMD'
ap_deploy priv '' '            privileged: true' '' '' '' | sed 's/allowPrivilegeEscalation: false/allowPrivilegeEscalation: true/' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "the policy refuses a privileged container with its message" grep -q 'denied request: approximation of an Autopilot rule: privileged containers are not allowed' "$LAST"
echo '## step 10d (deliberate): the host network namespace'
run <<'CMD'
ap_deploy hostnet '      hostNetwork: true' '' '' '' '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "the policy refuses hostNetwork" grep -q 'host namespaces are not allowed' "$LAST"
echo '## step 10e (deliberate): a hostPort'
run <<'CMD'
ap_deploy hostport '' '          ports: [{containerPort: 8080, hostPort: 8080}]' '' '' '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "the policy refuses a hostPort" grep -q 'hostPort is not allowed' "$LAST"
echo '## step 10f (deliberate): a hostPath outside /var/log'
run <<'CMD'
ap_deploy hostetc '' '' '            - {name: etc, mountPath: /host-etc, readOnly: true}' "$ETCVOL" '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "the policy refuses hostPath /etc" grep -q 'hostPath only under /var/log' "$LAST"
echo '## step 10g: a read-only hostPath under /var/log passes the policy (PodSecurity only warns)'
run <<'CMD'
ap_deploy logro '' '' '            - {name: logs, mountPath: /host-logs, readOnly: true}' "$LOGVOL" '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "a read-only /var/log mount is admitted" grep -q 'created (server dry run)' "$LAST"
echo '## step 10h (deliberate): the same hostPath mounted writable'
run <<'CMD'
ap_deploy logrw '' '' '            - {name: logs, mountPath: /host-logs}' "$LOGVOL" '' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "a writable /var/log mount is refused" grep -q 'mounted read-only' "$LAST"
echo '## step 10i (deliberate): the NET_ADMIN capability'
run <<'CMD'
ap_deploy netadmin '' '' '' '' ', add: ["NET_ADMIN"]' | kubectl apply --dry-run=server -f - 2>&1 | cut -c1-230
CMD
check "the policy refuses NET_ADMIN" grep -q 'NET_ADMIN is not allowed' "$LAST"
echo '## step 10j (deliberate): the same privileged container as a bare Pod, where Pod Security answers first'
cat >ap-pod.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: priv-pod, namespace: p10-11-ap}
spec:
  serviceAccountName: ap
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $AGN
      args: ["netexec", "--http-port=8080", "--udp-port=-1"]
      securityContext:
        allowPrivilegeEscalation: true
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
        privileged: true
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
run <<'CMD'
kubectl apply --dry-run=server -f ap-pod.yaml 2>&1 | cut -c1-230
CMD
check "Pod Security refuses the bare privileged Pod before the policy runs" grep -q 'violates PodSecurity "restricted:latest"' "$LAST"

echo '## step 11: Cilium is ready (agent, operator, Envoy, Hubble relay), and the node follows'
run <<'CMD'
kubectl -n kube-system rollout status daemonset/cilium --timeout=600s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=600s
kubectl -n kube-system rollout status daemonset/cilium-envoy --timeout=600s
kubectl -n kube-system rollout status deployment/hubble-relay --timeout=600s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl -n kube-system get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[0-9a-f]{8,10}-[a-z0-9]{5}//; s/^(cilium|cilium-envoy)-[a-z0-9]{5} /\1 /'
kubectl get gatewayclass
CMD
check "the cilium GatewayClass is accepted" bash -c "kubectl get gatewayclass cilium -o jsonpath='{.status.conditions[?(@.type==\"Accepted\")].status}' | grep -q True"
run <<'CMD'
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'KubeProxyReplacement|Hubble|Cilium:'
CMD

echo "## step 12: the web namespace: two backends, two clients, default-deny ingress, two allows"
cat >web.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata: {name: catalog, namespace: $NS, labels: {app: catalog, role: backend}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $AGN
      args: ["netexec", "--http-port=8080", "--udp-port=-1"]
      ports: [{name: http, containerPort: 8080}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Pod
metadata: {name: ui, namespace: $NS, labels: {app: ui, role: backend}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: $AGN
      args: ["netexec", "--http-port=8080", "--udp-port=-1"]
      ports: [{name: http, containerPort: 8080}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: $NS}
spec: {selector: {app: catalog}, ports: [{name: http, port: 80, targetPort: http}]}
---
apiVersion: v1
kind: Service
metadata: {name: ui, namespace: $NS}
spec: {selector: {app: ui}, ports: [{name: http, port: 80, targetPort: http}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client-ok, namespace: $NS, labels: {app: client, access: catalog}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: $CURL
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Pod
metadata: {name: client-denied, namespace: $NS, labels: {app: client}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: $CURL
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $NS}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: catalog-from-clients, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: catalog}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {access: catalog}}}]
      ports: [{protocol: TCP, port: 8080}]
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: backends-from-the-gateway, namespace: $NS}
spec:
  endpointSelector: {matchLabels: {role: backend}}
  ingress:
    - fromEntities: ["ingress"]
      toPorts: [{ports: [{port: "8080", protocol: TCP}]}]
YAML
run <<'CMD'
kubectl apply -f web.yaml
kubectl -n p10-11-web wait --for=condition=Ready pod --all --timeout=300s
kubectl -n p10-11-web get pods --no-headers | awk '{print $1, $2, $3}'
CMD

echo '## step 13: a Gateway and an HTTPRoute served by Cilium'
cat >gateway.yaml <<YAML
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata: {name: p10-11-pool}
spec:
  blocks:
    - cidr: "198.51.100.0/29"
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: shop, namespace: $NS}
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      hostname: shop.example.test
      allowedRoutes: {namespaces: {from: Same}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: shop, namespace: $NS}
spec:
  parentRefs: [{name: shop}]
  hostnames: ["shop.example.test"]
  rules:
    - matches: [{path: {type: PathPrefix, value: /api/catalog}}]
      filters:
        - type: URLRewrite
          urlRewrite: {path: {type: ReplacePrefixMatch, replacePrefixMatch: /}}
        - type: ResponseHeaderModifier
          responseHeaderModifier: {add: [{name: x-route, value: catalog}]}
      backendRefs: [{name: catalog, port: 80}]
    - matches: [{path: {type: PathPrefix, value: /}}]
      backendRefs: [{name: ui, port: 80}]
YAML
run <<'CMD'
kubectl apply -f gateway.yaml
kubectl -n p10-11-web wait --for=condition=Programmed gateway/shop --timeout=240s
kubectl -n p10-11-web get gateway,httproute
kubectl -n p10-11-web get httproute shop -o jsonpath='route Accepted: {.status.parents[0].conditions[?(@.type=="Accepted")].status}{"\n"}'
kubectl -n p10-11-web get service cilium-gateway-shop
CMD
check "the route is accepted by the Gateway" grep -q 'route Accepted: True' "$LAST"
GW=$(kubectl -n $NS get gateway shop -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)
echo "gateway address: $GW"
echo
# The Gateway reports Programmed before Envoy has the route: an early request is refused.
run <<'CMD'
for i in $(seq 1 30); do code=$(kubectl -n p10-11-web exec client-ok -- curl -s -o /dev/null -m 3 -w '%{http_code}' -H 'Host: shop.example.test' http://$GW/hostname 2>/dev/null); echo "try $i: HTTP $code"; [ "$code" = 200 ] && break; sleep 2; done
CMD
check "Envoy serves the route after a few tries" grep -q 'HTTP 200' "$LAST"
run <<'CMD'
kubectl -n p10-11-web exec client-ok -- curl -s -m 8 -H 'Host: shop.example.test' http://$GW/api/catalog/hostname; echo
kubectl -n p10-11-web exec client-ok -- curl -s -m 8 -H 'Host: shop.example.test' http://$GW/hostname; echo
kubectl -n p10-11-web exec client-ok -- curl -si -m 8 -H 'Host: shop.example.test' http://$GW/api/catalog/hostname | tr -d '\r' | grep -iE '^(HTTP/|x-route)'
CMD
check "the route reaches catalog, rewrites the prefix and adds the header" bash -c "grep -q '^catalog\$' '$LAST' && grep -q '^ui\$' '$LAST' && grep -qi '^x-route: catalog' '$LAST'"
echo '## step 13a (deliberate): a Host header the route does not name'
run <<'CMD'
kubectl -n p10-11-web exec client-ok -- curl -s -o /dev/null -m 8 -w 'status %{http_code}\n' -H 'Host: other.example.test' http://$GW/hostname
CMD
check "an unnamed host gets 404" grep -q 'status 404' "$LAST"

echo '## step 14: Hubble through the relay, one allowed and one denied flow'
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 >pf.log 2>&1 &
pf=$!
for i in $(seq 1 30); do hubble status --server localhost:4245 >/dev/null 2>&1 && break; sleep 2; done
run <<'CMD'
hubble status --server localhost:4245 | grep -E 'Healthcheck|Current/Max Flows|Connected Nodes'
CMD
run <<'CMD'
kubectl -n p10-11-web exec client-ok -- curl -s -m 8 http://catalog.p10-11-web.svc.cluster.local./hostname; echo
CMD
check "a labelled client reaches catalog" grep -q '^catalog$' "$LAST"
echo '## step 14a (deliberate): the unlabelled client is refused by the default-deny policy'
run <<'CMD'
kubectl -n p10-11-web exec client-denied -- curl -s -m 4 http://catalog.p10-11-web.svc.cluster.local./hostname; echo "curl exit=$?"
CMD
check "the unlabelled client times out" grep -q 'curl exit=[1-9]' "$LAST"
sleep 3
echo '## step 14b: what Hubble recorded for port 8080 in the namespace'
HQ='select(.flow.l4.TCP.destination_port == 8080) | "\(if (.flow.source.pod_name // "") == "" then ((.flow.source.labels // []) | join(",")) else .flow.source.pod_name end) -> \(.flow.destination.pod_name) \(.flow.verdict) \(.flow.drop_reason_desc // "-")"'
run <<'CMD'
hubble observe --server localhost:4245 --namespace p10-11-web --last 2000 -o json | jq -r "$HQ" | sort -u
CMD
check "Hubble shows client-ok forwarded to catalog" grep -q '^client-ok -> catalog FORWARDED' "$LAST"
check "Hubble shows client-denied dropped by policy" grep -q '^client-denied -> catalog DROPPED POLICY_DENIED' "$LAST"
check "Hubble shows the gateway path to ui forwarded" grep -qE 'ingress.* -> ui FORWARDED' "$LAST"

echo '## step 15: footprint'
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' p10-11-c-control-plane
awk '{if ($1 > m) m = $1} END {printf "highest of %d samples, one every 3 seconds: %.0f MiB\n", NR, m / 1048576}' mem.txt
docker exec p10-11-c-control-plane cat /sys/fs/cgroup/memory.peak | awk '{printf "cgroup memory.peak, which counts the page cache of unpacking images: %.0f MiB\n", $1/1048576}'
docker exec p10-11-c-control-plane crictl stats --output table 2>/dev/null | cut -c1-110
docker exec p10-11-c-control-plane crictl stats -o json 2>/dev/null | jq -r '"containers on the node: \(.stats | length), working set together: \(([.stats[].memory.workingSetBytes.value // "0" | tonumber] | add) / 1048576 | floor) MiB"'
cat /proc/pressure/memory 2>&1
CMD
peak=$(awk '{if ($1 > m) m = $1} END {print m + 0}' mem.txt)
check "the node container's sampled memory stayed under 1.8 GiB" test "${peak:-0}" -gt 0 -a "${peak:-0}" -lt 1932735283

echo '## summary'
echo "checks failed: $fails"
[ "$fails" = 0 ]
exit $?
