#!/usr/bin/env bash
# Chapter 18.11: posture and compliance as code. Tier A (kind).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must not already run Kyverno or the Trivy Operator
# (the preflight refuses, exit 2). It needs a linux/amd64 host with Docker on the
# same host as kind: it uses docker exec and docker cp on the node. Nothing here reaches a cloud account. The script downloads its
# tools from their release pages (GitHub, Helm chart repositories and image
# registries), each at a pinned release, and checks every download against the
# SHA-256 the release publishes and against a digest pinned in this file.
#
# What it shows, in five parts:
#   1  kube-bench v0.16.0 pinned to cis-1.12, run on the control-plane node as
#      a CI gate. The exit code, a list of accepted failures with expiry dates,
#      stored results with a checksum, and a deliberate drift the gate catches.
#   2  kubescape, trivy k8s and Trivy Operator ClusterComplianceReport read
#      control by control, and set beside kube-bench for the same CIS sections.
#   3  Kyverno policies in Audit, each tagged with control IDs, and the
#      PolicyReports they produce, joined to those IDs as retained evidence.
#   4  An evidence bundle: scan state by image digest, a control map with SOC 2
#      and SSDF columns, the bundle pushed to a local registry by digest,
#      signed, attested and queried back as an auditor would.
#   5  Prowler's Kubernetes provider, run from a container against the cluster
#      with a read-only ServiceAccount token.
#
# It creates four namespaces, all labelled restricted: p18-11-app,
# p18-11-kyverno, p18-11-trivy and p18-11-prowler. It also creates cluster
# scoped objects (Kyverno and Trivy Operator CRDs and RBAC, four Kyverno
# policies, one read-only ClusterRole), a registry container named
# p18-11-registry on the Docker host, and files under /opt/kb on the kind node.
# It changes the mode of one file on the kind node for one deliberate step and
# restores it. It deletes everything it created. No lab workload is privileged.
#
# Deliberate failing steps are labelled "deliberate" in their step line.
set +e

# Read commands from stdin, one per line (a line ending in a backslash joins the
# next), print each exactly as it runs, then run it.
run() {
  local line cmd
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    cmd=$line
    while [[ "$cmd" == *'\' ]]; do IFS= read -r line || break; cmd=$cmd$'\n'$line; done
    printf '$ %s\n' "$cmd"
    eval "$cmd" 2>&1 </dev/null
    echo
  done
}
note() { [ -n "$LAB_SUMMARY" ] && echo "$*" >> "$LAB_SUMMARY"; return 0; }
tick() { printf '# elapsed: %ss\n\n' "$SECONDS"; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac

# Preflight: the lab installs Kyverno and the Trivy Operator and removes them at
# the end, CRDs included, so it needs a cluster that has neither. Refuse before
# anything is created if either is there (for example from 05.07 or 05.08).
found=$( { kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|aquasecurity\.github\.io'
           kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno
           kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -iE 'kyverno|trivy-operator'; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Kyverno or Trivy Operator objects, and the cleanup would delete them:" >&2
  echo "$found" >&2
  exit 2
fi

# Tools, at pinned releases. Each hash is the one the release publishes.
KB_VER=0.16.0;     KB_SHA=82dbc7e598740dc9344d41f8ad0b8210d57c4c00bdb2c5f1d8a69a2b98baddcf
KS_VER=4.0.21;     KS_SHA=7a997a0d46ea37f83fa33d318e615721f569f3721b36a96f7f2c0254b6570fae
TRIVY_VER=0.76.1;  TRIVY_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
COSIGN_VER=3.1.4;  COSIGN_SHA=424e2c97d0b45fd7a6b608a87f090f35633f4c23ece5f092d48bba11aaf4bbfa
ORAS_VER=1.4.0;    ORAS_SHA=d8e1dce2fd8ce996f1d901845b688eb0cf505a6082897606f053825bb47935d1
# Charts, by the SHA-256 of the packaged chart that the repository index publishes.
KYVERNO_CHART=3.9.2;  KYVERNO_SHA=f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
TRIVYOP_CHART=0.38.1; TRIVYOP_SHA=9c1de16f159bb9e1fca820b43cd7c5b1475fa869c2ce90541db0e747e8a4c674
# Third-party images, by digest, with the tag in a comment.
REG_IMAGE='registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3'
CURL_IMAGE='docker.io/curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777'  # curlimages/curl:8.22.0
PAUSE_IMAGE='registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c'  # pause:3.10.1
PROWLER_IMAGE='docker.io/prowlercloud/prowler@sha256:33862a34842c21148baf27eb8c011df5af1c2c905417548c386cf5d3a3d25256'  # prowler:5.54.0
REG=localhost:5000
KB_NODE_DIR=/opt/kb
MANIFEST=/etc/kubernetes/manifests/kube-apiserver.yaml

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin results
export PATH="$work/bin:$PATH"
export KS_CACHE_DIR="$work/ks-cache"
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
ORIG_MODE=''

# Download URL, then check it against the checksum file the release publishes
# and against the hash pinned in this script.  fetch URL SUMS_URL PINNED_SHA256
fetch() {
  local f=${1##*/}
  rm -f "$f"
  if curl -fsSL -o "$f" "$1" && curl -fsSL -o "$f.sums" "$2" &&
    grep " $f\$" "$f.sums" | sha256sum -c - &&
    echo "$3  $f" | sha256sum -c -; then
    return 0
  fi
  # Fail closed: a download that did not pass both checks must not stay behind
  # for the tar and install lines after the run block to pick up.
  rm -f "$f"
  echo "fetch: $f did not pass its checksum checks; removed" >&2
  return 1
}

# Pull a chart from its repository and check the packaged chart against the
# digest the repository index publishes and against the pinned one. The
# repository is named on the command line, so the reader's Helm repository
# list is not touched.
#   chart_fetch REPO_URL CHART VERSION PINNED_SHA256
chart_fetch() {
  local f="$2-$3.tgz" pub
  rm -f "$f"
  if helm pull "$2" --repo "$1" --version "$3" &&
    curl -fsSL -o "$2-index.yaml" "${1%/}/index.yaml" &&
    pub=$(awk -v n="$2" -v v="$3" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm==n {print d}' "$2-index.yaml") &&
    echo "$pub  $f" | sha256sum -c - &&
    echo "$4  $f" | sha256sum -c -; then
    return 0
  fi
  # Fail closed: a tarball that did not pass both checks must not stay behind
  # for the helm install on the next line to pick up.
  rm -f "$f"
  echo "chart_fetch: $f did not pass its digest checks; removed, not installing" >&2
  return 1
}

# The gate the CI job runs on kube-bench's JSON. It fails on a failing check
# that nobody accepted, and on an accepted check whose date has passed.
cat > kb-gate.sh <<'SH'
#!/usr/bin/env bash
# usage: kb-gate.sh RESULTS.json ACCEPTED.txt
# ACCEPTED.txt holds one line per accepted failure: ID EXPIRES-YYYY-MM-DD REASON
res=$1 acc=$2 today=$(date -u +%F) rc=0
# Fail closed: an unreadable or empty result is not a clean one.
jq -e '[.Controls[].tests[].results[]]|length>0' "$res" >/dev/null 2>&1 || { echo "gate: results unreadable or empty"; exit 2; }
[ -r "$acc" ] || { echo "gate: accepted list unreadable"; exit 2; }
jq -r '[.Controls[].tests[].results[]|select(.status=="FAIL")|.test_number]|unique[]' "$res" | sort > gate-failing.txt
grep -v '^#' "$acc" | awk 'NF {print $1, $2}' | sort > gate-accepted.txt
while read -r id exp; do
  grep -qx "$id" gate-failing.txt || { echo "stale:   $id is accepted and no longer fails"; continue; }
  [[ "$exp" < "$today" ]] && { echo "EXPIRED: $id was accepted until $exp"; rc=1; }
done < gate-accepted.txt
while read -r id; do
  awk -v i="$id" '$1 == i {f = 1} END {exit !f}' gate-accepted.txt || { echo "NEW:     $id fails and nobody accepted it"; rc=1; }
done < gate-failing.txt
echo "gate: $(wc -l < gate-failing.txt | tr -d ' ') failing, $(wc -l < gate-accepted.txt | tr -d ' ') accepted, exit $rc"
exit $rc
SH
chmod +x kb-gate.sh

# One kube-bench run on the node: the pinned benchmark, JSON out, a distinct exit code.
kb_run() {
  docker exec "$NODE" "$KB_NODE_DIR/kube-bench" run --config-dir "$KB_NODE_DIR/cfg" \
    --benchmark cis-1.12 --json --outputfile "$KB_NODE_DIR/results.json" --exit-code 10 >/dev/null 2>kb.err
  local rc=$?
  docker cp "$NODE:$KB_NODE_DIR/results.json" "$1" >/dev/null
  echo "kube-bench exit=$rc"
  jq -c '.Totals' "$1"
}

# Status of one CIS section in each tool's JSON.
kb_status() { jq -r --arg id "$1" '[.Controls[].tests[].results[]|select(.test_number==$id)|.status][0] // "absent"' kb-results.json; }
ks_status() { jq -r --arg id "$1" '.summaryDetails.controls[$id].status // "absent"' ks-cis.json; }

# Wait for the operator to write its reports; 0 when the NSA report has controls.
wait_compliance() {
  local i n s
  for i in $(seq 1 40); do
    n=$(kubectl get configauditreports -A --no-headers 2>/dev/null | wc -l | tr -d ' ')
    s=$(kubectl get clustercompliancereport k8s-nsa-1.0 -o json 2>/dev/null | jq -r '(.status.summaryReport.controlCheck // [])|length')
    [ "$n" -ge 8 ] && [ "${s:-0}" -gt 0 ] && break
    sleep 5
  done
  echo "config audit reports: $n, controls in the NSA report: ${s:-0}"
}

# Wait until Kyverno has written a result for each of 2 Pods under 4 policies.
wait_reports() {
  local i n
  for i in $(seq 1 60); do
    n=$(kubectl get policyreport -n p18-11-app -o json 2>/dev/null | jq '[.items[].results[]?]|length')
    [ "${n:-0}" -ge 8 ] && break
    sleep 3
  done
  echo "results in the PolicyReports: ${n:-0}"
}

# The same CIS sections, as kube-bench and kubescape report them.
cis_table() {
  local cis ksid title
  printf '%-8s %-11s %-11s %-9s %s\n' CIS kube-bench kubescape prowler control
  while read -r cis ksid title; do
    printf '%-8s %-11s %-11s %-9s %s\n' "$cis" "$(kb_status "$cis")" "$(ks_status "$ksid")" "$(pw_status "$cis")" "$title"
  done <<'TSV'
1.1.1 C-0092 API server pod specification file permissions
1.1.12 C-0103 etcd data directory ownership
1.2.15 C-0129 API server --profiling is false
1.2.16 C-0130 API server --audit-log-path is set
4.1.1 C-0162 kubelet service file permissions
4.1.9 C-0170 kubelet config file permissions
5.1.6 C-0190 service account tokens mounted only where necessary
5.2.2 C-0193 privileged containers
5.2.7 C-0198 root containers
5.3.2 C-0206 every namespace has a NetworkPolicy
TSV
}

# Per CIS section: kube-bench's totals, kubescape's statuses.
cis_sections() {
  local s
  printf '%-8s %-28s %-34s %s\n' section 'kube-bench pass/fail/warn' 'kubescape passed/failed/skipped' 'prowler pass/fail/manual'
  for s in 1 2 3 4 5; do
    printf '%-8s %-28s %-34s %s\n' "$s" \
      "$(jq -r --arg s "$s" '.Controls[]|select(.id==$s)|"\(.total_pass)/\(.total_fail)/\(.total_warn)"' kb-results.json)" \
      "$(jq -r --arg s "CIS-$s." '[.summaryDetails.controls[]|select(.name|startswith($s))|.status]|"\(map(select(.=="passed"))|length)/\(map(select(.=="failed"))|length)/\(map(select(.=="skipped"))|length)"' ks-cis.json)" \
      "$(awk -v s="$s" 'split($1, a, ".") && a[1] == s {c[$2]++} END {printf "%d/%d/%d", c["PASS"], c["FAIL"], c["MANUAL"]}' pw-status.txt)"
  done
}

# Wait for the lab's CRDs and namespaces to go.
wait_gone() {
  local i left nsleft
  for i in $(seq 1 60); do
    left=$(kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io|aquasecurity\.github\.io')
    nsleft=$(kubectl get ns -o name | grep -c p18-11)
    [ "$left" = 0 ] && [ "$nsleft" = 0 ] && break
    sleep 3
  done
  echo "custom resource definitions left: $left"
  echo "p18-11 namespaces left: $nsleft"
  echo "containers left: $(docker ps -a --filter name=p18-11 --format '{{.Names}}' | wc -l | tr -d ' ')"
}

cleanup() {
  echo '## cleanup: everything this run created'
  if [ -n "$ORIG_MODE" ]; then docker exec "$NODE" chmod "$ORIG_MODE" "$MANIFEST" >/dev/null 2>&1; fi
  docker exec "$NODE" rm -rf "$KB_NODE_DIR" >/dev/null 2>&1
  run <<'CMD'
kubectl delete clusterpolicy p18-11-no-privileged p18-11-run-as-non-root p18-11-approved-registry p18-11-digest-pinned --ignore-not-found --wait=false
kubectl delete pod ok offlist -n p18-11-app --ignore-not-found --wait=false
kubectl delete clusterrolebinding p18-11-prowler-read --ignore-not-found
kubectl delete clusterrole p18-11-prowler-read --ignore-not-found
CMD
  run <<'CMD'
helm uninstall kyverno -n p18-11-kyverno --wait --timeout 3m
helm uninstall trivy -n p18-11-trivy --wait --timeout 3m
docker rm -f p18-11-registry
CMD
  kubectl delete ns p18-11-app p18-11-kyverno p18-11-trivy p18-11-prowler --ignore-not-found --wait=false >/dev/null 2>&1
  # The preflight found none of these before the run, so what matches now came from this run's two charts.
  kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|aquasecurity\.github\.io' | xargs -r kubectl delete --wait=false >/dev/null 2>&1
  kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -iE 'kyverno|trivy-operator|p18-11' | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  echo '## cleanup: what is left'
  run <<'CMD'
wait_gone
CMD
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## step 0: the tools, each at a pinned release and checked against its published SHA-256'
run <<CMD
fetch https://github.com/aquasecurity/kube-bench/releases/download/v$KB_VER/kube-bench_${KB_VER}_linux_amd64.tar.gz https://github.com/aquasecurity/kube-bench/releases/download/v$KB_VER/kube-bench_${KB_VER}_checksums.txt $KB_SHA
fetch https://github.com/kubescape/kubescape/releases/download/v$KS_VER/kubescape_${KS_VER}_linux_amd64 https://github.com/kubescape/kubescape/releases/download/v$KS_VER/checksums.sha256 $KS_SHA
fetch https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_VER/trivy_${TRIVY_VER}_Linux-64bit.tar.gz https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_VER/trivy_${TRIVY_VER}_checksums.txt $TRIVY_SHA
fetch https://github.com/sigstore/cosign/releases/download/v$COSIGN_VER/cosign-linux-amd64 https://github.com/sigstore/cosign/releases/download/v$COSIGN_VER/cosign_checksums.txt $COSIGN_SHA
fetch https://github.com/oras-project/oras/releases/download/v$ORAS_VER/oras_${ORAS_VER}_linux_amd64.tar.gz https://github.com/oras-project/oras/releases/download/v$ORAS_VER/oras_${ORAS_VER}_checksums.txt $ORAS_SHA
CMD
# The run block prints the checks. This silent gate stops the lab if any of the
# five downloads failed them (fetch removes a file that did).
for f in "kube-bench_${KB_VER}_linux_amd64.tar.gz" "kubescape_${KS_VER}_linux_amd64" \
  "trivy_${TRIVY_VER}_Linux-64bit.tar.gz" cosign-linux-amd64 "oras_${ORAS_VER}_linux_amd64.tar.gz"; do
  [ -s "$f" ] || { echo "$f did not pass its checksum checks; stopping" >&2; exit 2; }
done
mkdir -p kb-node
tar -xzf "kube-bench_${KB_VER}_linux_amd64.tar.gz" -C kb-node
tar -xzf "trivy_${TRIVY_VER}_Linux-64bit.tar.gz" -C bin trivy
tar -xzf "oras_${ORAS_VER}_linux_amd64.tar.gz" -C bin oras
install -m 0755 "kubescape_${KS_VER}_linux_amd64" bin/kubescape
install -m 0755 cosign-linux-amd64 bin/cosign
run <<'CMD'
trivy --version | head -1
kubescape version | head -1
cosign version | grep GitVersion
oras version | head -1
"$work/kb-node/kube-bench" version
helm version --short
kubectl version --client -o json | jq -r '.clientVersion.gitVersion'
kubectl get node -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}{"\n"}'
CMD
docker pull -q "$PROWLER_IMAGE" >/dev/null 2>&1 &
PULL_PID=$!
tick

echo '## part 1: kube-bench as a CI gate'

echo '## step 1: kube-bench runs on the node itself: copy the binary and its profiles in'
run <<'CMD'
docker exec "$NODE" sh -c 'command -v ps && uname -sr'
docker exec "$NODE" rm -rf "$KB_NODE_DIR"
docker cp kb-node "$NODE:$KB_NODE_DIR" && echo "copied to $KB_NODE_DIR on the node"
docker exec "$NODE" "$KB_NODE_DIR/kube-bench" version
ls kb-node/cfg | grep -c . | xargs echo "profile directories shipped in the release:"
ls kb-node/cfg | grep 'cis-1.12'
CMD

echo '## step 2: one run with the benchmark pinned; the exit code is 10 when a check fails, and warnings do not count'
run <<'CMD'
kb_run kb-results.json
jq -r '.Controls[]|"section \(.id) \(.text): pass \(.total_pass) fail \(.total_fail) warn \(.total_warn)"' kb-results.json
CMD

echo '## step 3: the failing checks, by ID'
run <<'CMD'
jq -r '.Controls[].tests[].results[]|select(.status=="FAIL")|"\(.test_number) \(.test_desc)"' kb-results.json
CMD

echo '## step 4: section 5 holds every policy check, and none of them is automated'
run <<'CMD'
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|.status' kb-results.json | sort | uniq -c
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|select(.test_number=="5.2.2")|"\(.test_number) \(.status) \(.test_desc)"' kb-results.json
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|select(.status=="PASS")|"\(.test_number) \(.status) \(.test_desc)"' kb-results.json
CMD

future=$(date -u -d '+180 days' +%F 2>/dev/null || date -u -v+180d +%F)
past=$(date -u -d '-30 days' +%F 2>/dev/null || date -u -v-30d +%F)
cat > accepted.txt <<ACC
# ID  EXPIRES  REASON. Each line is a failure someone accepted, with a date.
1.1.12 $future kind runs etcd as root, so its data directory is not etcd:etcd. Lab cluster only.
1.2.5 $future kind sets no --kubelet-certificate-authority. Lab cluster only.
1.2.15 $future kubeadm leaves --profiling at its default. Lab cluster only.
1.2.16 $future kind sets no audit log flags. Lab cluster only.
1.2.17 $future kind sets no audit log flags. Lab cluster only.
1.2.18 $future kind sets no audit log flags. Lab cluster only.
1.2.19 $future kind sets no audit log flags. Lab cluster only.
1.2.30 $future kubeadm leaves token expiry extension at its default. Lab cluster only.
1.3.2 $future kubeadm leaves --profiling at its default. Lab cluster only.
1.4.1 $future kubeadm leaves --profiling at its default. Lab cluster only.
4.1.1 $future kind writes the kubelet service file with mode 644. Lab cluster only.
4.1.9 $future kind writes the kubelet config file with mode 644. Lab cluster only.
ACC

echo '## step 5: the gate on that run, with the accepted failures and their dates'
run <<'CMD'
grep -vc '^#' accepted.txt | xargs echo "accepted entries:"
./kb-gate.sh kb-results.json accepted.txt; echo "gate exit=$?"
CMD

echo '## step 6: store the result, named by date and benchmark, with a checksum'
run <<'CMD'
stamp=$(date -u +%Y%m%dT%H%M%SZ)
cp kb-results.json "results/$stamp-kube-bench-cis-1.12.json"
(cd results && sha256sum ./*.json | tee SHA256SUMS | sed 's/^[0-9a-f]\{64\}/<sha256>/')
(cd results && sha256sum -c SHA256SUMS)
CMD

echo '## step 7: deliberate drift, the API server manifest made world-writable on the node, then the gate'
ORIG_MODE=$(docker exec "$NODE" stat -c %a "$MANIFEST" 2>/dev/null)
run <<'CMD'
echo "mode before: $ORIG_MODE"
docker exec "$NODE" chmod 777 "$MANIFEST"
kb_run kb-drift.json
./kb-gate.sh kb-drift.json accepted.txt; echo "gate exit=$?"
CMD

echo '## step 8: restore the mode, run again, and the gate is clean'
run <<'CMD'
docker exec "$NODE" chmod "$ORIG_MODE" "$MANIFEST" && echo "mode restored: $(docker exec "$NODE" stat -c %a "$MANIFEST")"
ORIG_MODE=''
kb_run kb-after.json
./kb-gate.sh kb-after.json accepted.txt; echo "gate exit=$?"
CMD

echo '## step 9: deliberate, a lapsed date fails the gate, and so does a result file that is empty or missing'
sed "s/^1.2.15 [0-9-]*/1.2.15 $past/" accepted.txt > accepted-lapsed.txt
run <<'CMD'
./kb-gate.sh kb-results.json accepted-lapsed.txt; echo "gate exit=$?"
printf '' > kb-empty.json
./kb-gate.sh kb-empty.json accepted.txt; echo "gate exit=$?"
./kb-gate.sh kb-missing.json accepted.txt; echo "gate exit=$?"
CMD
tick

echo '## part 2: three scanners that read the API, set beside kube-bench'

echo '## step 10: kubescape, rules fetched once into a local directory so the scan reads them from disk'
run <<'CMD'
kubescape download artifacts --output art 2>&1 | tail -2
ls art | wc -l | xargs echo "files in art/:"
kubescape list frameworks 2>/dev/null | grep -E 'SOC2|NSA|cis-v1.12.0|MITRE'
CMD

echo '## step 11: kubescape scans the cluster against the NSA and CIS 1.12 frameworks; the threshold is deliberately set high'
run <<'CMD'
kubescape scan framework nsa,cis-v1.12.0 --use-artifacts-from art --keep-local --kube-context "$ctx" --format json --format-version v2 --output ks-cis.json --compliance-threshold 95 >ks.out 2>ks.err; echo "kubescape exit=$?"
grep -E 'compliance-score|below permitted' ks.out ks.err | head -3
jq -r '.summaryDetails.frameworks[]|"\(.name): compliance score \(.complianceScore), controls \(.controls|length)"' ks-cis.json
jq -r '[.summaryDetails.controls[].status]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' ks-cis.json
CMD

echo '## step 12: the controls kubescape could not evaluate from the API alone'
run <<'CMD'
jq -r '.summaryDetails.controls|to_entries[]|select(.value.status!="passed" and .value.status!="failed")|"\(.value.status)\t\(.key)\t\(.value.name)"' ks-cis.json | sort | head -8
jq -r '.summaryDetails.controls|to_entries[]|select(.value.status=="skipped")|.key' ks-cis.json | wc -l | xargs echo "skipped controls:"
CMD

echo '## step 13: a control is judged on a kind of object; CIS 5.2.2 reads namespaces, the NSA privileged control reads workloads'
run <<'CMD'
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0193" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-1) "/" $NF}' | sort | head -5
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0057" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-2) "/" $(NF-1) "/" $NF}' | sort
CMD

echo '## step 14: trivy k8s reads the same objects against the Pod Security restricted profile, with the node collector off'
run <<'CMD'
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-pss-restricted-0.1 --report summary --format table --exit-code 1 --quiet >trivy-pss.txt 2>trivy-k8s.err; echo "trivy exit=$?"
head -24 trivy-pss.txt
CMD
echo '## step 15: the same scan as JSON, and the controls that fail, read by a script, since the exit code above did not'
run <<'CMD'
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-pss-restricted-0.1 --report summary --format json --output trivy-pss.json --quiet 2>>trivy-k8s.err; echo "trivy exit=$?"
jq -c 'keys' trivy-pss.json
jq -r '.SummaryControls[]|select(.TotalFail>0)|"\(.ID) \(.Name) failing=\(.TotalFail)"' trivy-pss.json | head -12
CMD
echo '## step 16: the NSA spec in detail, one control per line'
run <<'CMD'
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-nsa-1.0 --report all --format json --output trivy-nsa.json --quiet 2>>trivy-k8s.err; echo "trivy exit=$?"
jq -c '{ID,Title}' trivy-nsa.json
jq -r '.Results[]|select(.ID=="1.2")|.Results[]?|"\(.Target) \([.Misconfigurations[]?.ID]|unique|join(","))"' trivy-nsa.json | head -5
jq -r '.Results[]|"\(.ID) \(.Name) severity=\(.Severity) results=\((.Results//[])|length)"' trivy-nsa.json | head -8
CMD
tick

echo '## step 17: Trivy Operator, installed with the compliance scanner on, in a restricted namespace'
cat > trivy-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-trivy
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
cat > trivy-values.yaml <<'YAML'
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 10000
  runAsGroup: 10000
  seccompProfile:
    type: RuntimeDefault
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
operator:
  scanJobsConcurrentLimit: 1
  vulnerabilityScannerEnabled: false
  sbomGenerationEnabled: false
  exposedSecretScannerEnabled: false
  configAuditScannerEnabled: true
  rbacAssessmentScannerEnabled: true
  infraAssessmentScannerEnabled: false
  clusterComplianceEnabled: true
trivyOperator:
  scanJobPodTemplatePodSecurityContext:
    runAsNonRoot: true
    runAsUser: 10000
    runAsGroup: 10000
    seccompProfile:
      type: RuntimeDefault
image:
  tag: "0.36.1@sha256:05191a514247ae644dd5cc71306a94f44faff0a6a3fa817235911b911ecebcb9"
trivy:
  image:
    tag: "0.76.1@sha256:790fd66d1697395d8693d1acaa1ea702406a20f109b6fc7bac8db623eca6c06c"
compliance:
  cron: "* * * * *"
  specs:
    - k8s-nsa-1.0
    - k8s-pss-baseline-0.1
    - k8s-pss-restricted-0.1
    - k8s-cis-1.23
YAML
run <<CMD
kubectl apply -f trivy-ns.yaml
chart_fetch https://aquasecurity.github.io/helm-charts/ trivy-operator $TRIVYOP_CHART $TRIVYOP_SHA
helm upgrade --install trivy ./trivy-operator-$TRIVYOP_CHART.tgz --namespace p18-11-trivy -f trivy-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
kubectl -n p18-11-trivy get deploy
CMD

echo '## step 18: what the operator may read, asked of the API server'
run <<'CMD'
SA=$(kubectl -n p18-11-trivy get sa -o name | grep operator | head -1 | cut -d/ -f2)
for v in get list; do echo "$v secrets in every namespace: $(kubectl auth can-i $v secrets --all-namespaces --as=system:serviceaccount:p18-11-trivy:$SA)"; done
echo "create pods in kube-system: $(kubectl auth can-i create pods -n kube-system --as=system:serviceaccount:p18-11-trivy:$SA)"
CMD

echo '## step 19: the ClusterComplianceReports, once the operator has scanned the workloads'
run <<'CMD'
wait_compliance
kubectl get clustercompliancereport
kubectl get clustercompliancereport -o json | jq -r '.items[]|"\(.metadata.name): controls \((.status.summaryReport.controlCheck//[])|length), failing controls \([(.status.summaryReport.controlCheck//[])[]|select((.totalFail//0)>0)]|length), status keys \(.status|keys|join(","))"'
CMD

echo '## step 20: one report, control by control'
run <<'CMD'
kubectl get clustercompliancereport k8s-nsa-1.0 -o json | jq -r '.status.summaryReport.controlCheck[]|"\(.id) \(.name) severity=\(.severity) totalFail=\(.totalFail)"' | head -30
CMD

echo '## step 21: a read-only ServiceAccount for Prowler, in a restricted namespace'
cat > prowler.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-prowler
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: prowler
  namespace: p18-11-prowler
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p18-11-prowler-read
rules:
  - apiGroups: [""]
    resources: ["pods", "configmaps", "nodes", "namespaces"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterrolebindings", "rolebindings", "clusterroles", "roles"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p18-11-prowler-read
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p18-11-prowler-read
subjects:
  - kind: ServiceAccount
    name: prowler
    namespace: p18-11-prowler
YAML
run <<'CMD'
kubectl apply -f prowler.yaml
for v in get; do echo "$v secrets as prowler: $(kubectl auth can-i $v secrets --all-namespaces --as=system:serviceaccount:p18-11-prowler:prowler)"; done
echo "list pods as prowler: $(kubectl auth can-i list pods --all-namespaces --as=system:serviceaccount:p18-11-prowler:prowler)"
CMD

echo '## step 22: Prowler runs against the CIS 1.12 framework, with a token that lasts 20 minutes'
wait $PULL_PID
mkdir -p pw pw-out && chmod 777 pw-out
TOKEN=$(kubectl -n p18-11-prowler create token prowler --duration=20m)
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > pw/ca.crt
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
PW_KUBECONFIG="$work/pw/kubeconfig"
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-cluster kind --server="$SERVER" --certificate-authority=pw/ca.crt --embed-certs=true >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-credentials prowler --token="$TOKEN" >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-context kind --cluster=kind --user=prowler >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config use-context kind >/dev/null
chmod 644 pw/kubeconfig
unset TOKEN
run <<'CMD'
timeout 900 docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp \
  -v "$work/pw:/pw:ro" -v "$work/pw-out:/out" "$PROWLER_IMAGE" \
  kubernetes --kubeconfig-file /pw/kubeconfig --compliance cis_1.12_kubernetes -M csv json-ocsf -o /out -b > prowler.out 2> prowler.err; echo "prowler exit=$?"
head -n 6 prowler.err | cut -c1-200
tail -n 30 prowler.out
CMD
echo '## step 23: Prowler results, by CIS requirement'
cat > pw-status.py <<'PY'
import csv, sys, collections
seen = collections.defaultdict(set)
for row in csv.DictReader(open(sys.argv[1]), delimiter=';'):
    seen[row['REQUIREMENTS_ID']].add(row['STATUS'])
for key in sorted(seen):
    print(key, 'FAIL' if 'FAIL' in seen[key] else 'PASS' if 'PASS' in seen[key] else sorted(seen[key])[0])
PY
PW_CSV=$(ls pw-out/compliance/*cis_1.12_kubernetes*.csv 2>/dev/null | head -1)
python3 -I pw-status.py "$PW_CSV" > pw-status.txt 2>pw-status.err
pw_status() { awk -v id="$1" '$1 == id {print $2; f = 1} END {if (!f) print "absent"}' pw-status.txt; }
run <<'CMD'
find pw-out -type f | sed "s#^pw-out/##" | sed 's/[0-9]\{14\}/<time>/' | sort
wc -l < pw-status.txt | xargs echo "CIS requirements Prowler reports on:"
awk '{print $2}' pw-status.txt | sort | uniq -c
grep -h -o 'posture for Kubernetes v[0-9.]* - v[0-9.]*' "$PW_CSV" | sort -u
CMD
tick

echo '## step 24: the same fact, privileged containers, in each tool, for kube-system'
run <<'CMD'
echo "kube-bench 5.2.2: $(kb_status 5.2.2), prowler 5.2.2: $(pw_status 5.2.2)"
echo "kubescape C-0057 failed resources in kube-system:"
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0057" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-2) "/" $(NF-1) "/" $NF}' | grep '^kube-system/' | sort
echo "trivy k8s, Privileged Containers, in the NSA spec:"
jq -r '.Results[]|select(.ID=="1.2")|.Results[]?|.Target' trivy-nsa.json | sort
echo "trivy operator config audit, KSV017 failing, in kube-system:"
kubectl get configauditreports -n kube-system -o json | jq -r '.items[]|select(.report.checks[]?|select((.checkID|test("KSV-?0*17$")) and .success==false))|"\(.metadata.labels["trivy-operator.resource.kind"])/\(.metadata.labels["trivy-operator.resource.name"])"' | sort -u
CMD

echo '## step 25: the same CIS sections in kube-bench, kubescape and Prowler, by section and by control'
run <<'CMD'
cis_sections
cis_table
CMD

echo '## step 26: the operator CIS spec is version 1.23, and its node checks need the node collector, which is off here'
run <<'CMD'
kubectl get clustercompliancereport k8s-cis-1.23 -o json | jq -r '.status.summaryReport.controlCheck as $c|"controls: \($c|length), with a failure count: \([$c[]|select(.totalFail!=null)]|length), without: \([$c[]|select(.totalFail==null)]|length)"'
kubectl get clustercompliancereport k8s-cis-1.23 -o json | jq -r '.status.summaryReport.controlCheck[]|select(.id|test("^(1.1.1|1.2.16|4.1.1|5.2.2|5.2.6)$"))|"\(.id) \(.name) totalFail=\(.totalFail)"'
echo "kube-bench 4.1.1: $(kb_status 4.1.1), prowler 4.1.1: $(pw_status 4.1.1)"
CMD
tick

echo '## part 3: policy reports as retained evidence'

echo '## step 27: Kyverno, chart checked against its published digest, images pinned by digest'
cat > kyverno-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-kyverno
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML
cat > kyverno-values.yaml <<'YAML'
admissionController:
  replicas: 1
  initContainer:
    image:
      tag: "v1.19.2@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4"  # kyvernopre
  container:
    image:
      tag: "v1.19.2@sha256:c8c4dd09e720d2cd7fd24ca73ac28e46651001372f988e0cba3f2f612f04b955"  # kyverno
reportsController:
  replicas: 1
  image:
    tag: "v1.19.2@sha256:5fb6d3e738050dbce84f60ecabaede7665fbe0578d07c1e8c912443b035e79c3"  # reports-controller
backgroundController:
  enabled: false
cleanupController:
  enabled: false
crds:
  migration:
    image:
      tag: "v1.19.2@sha256:322ec5044d600930cb3af0e56dc33154a2d1d1fba58f4cadad3f47be7e78b11c"  # kyverno-cli
webhooksCleanup:
  image:
    tag: "v1.19.2@sha256:02600428e7c956e222f4376413525866ed9fec28e6bcb1222774ce6bf5fc904a"  # readiness-checker
features:
  generateValidatingAdmissionPolicy:
    enabled: false
  validatingAdmissionPolicyReports:
    enabled: false
YAML
run <<CMD
kubectl apply -f kyverno-ns.yaml
chart_fetch https://kyverno.github.io/kyverno/ kyverno $KYVERNO_CHART $KYVERNO_SHA
helm upgrade --install kyverno ./kyverno-$KYVERNO_CHART.tgz --namespace p18-11-kyverno -f kyverno-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
kubectl -n p18-11-kyverno get deploy
CMD

echo '## step 28: the lab namespace, restricted, with default-deny'
cat > app-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-11-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: app
  namespace: p18-11-app
automountServiceAccountToken: false
YAML
run <<'CMD'
kubectl apply -f app-ns.yaml
for i in $(seq 1 60); do kubectl -n p18-11-app get serviceaccount default -o name >/dev/null 2>&1 && break; sleep 1; done
kubectl get ns p18-11-app -L pod-security.kubernetes.io/enforce
CMD

echo '## step 29: four policies in Audit, each tagged with the control IDs it evidences'
cat > policies.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-no-privileged
  annotations:
    policies.kyverno.io/title: Privileged containers are not admitted
    policies.kyverno.io/category: Pod Security
    policies.kyverno.io/severity: high
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "CIS-1.12:5.2.2 SOC2:CC6.1 SSDF:PW.9"
spec:
  background: true
  rules:
    - name: no-privileged
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "privileged must be false"
        pattern:
          spec:
            containers:
              - =(securityContext):
                  =(privileged): "false"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-run-as-non-root
  annotations:
    policies.kyverno.io/title: Pods run as a non-root user
    policies.kyverno.io/category: Pod Security
    policies.kyverno.io/severity: medium
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "CIS-1.12:5.2.7 SOC2:CC6.1 SSDF:PW.9"
spec:
  background: true
  rules:
    - name: run-as-non-root
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "runAsNonRoot must be true"
        pattern:
          spec:
            securityContext:
              runAsNonRoot: "true"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-approved-registry
  annotations:
    policies.kyverno.io/title: Images come from an approved registry
    policies.kyverno.io/category: Supply Chain
    policies.kyverno.io/severity: high
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "SOC2:CC6.8 SSDF:PW.4"
spec:
  background: true
  rules:
    - name: approved-registry
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "images must come from docker.io/curlimages/"
        pattern:
          spec:
            containers:
              - image: "docker.io/curlimages/*"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-digest-pinned
  annotations:
    policies.kyverno.io/title: Images are pinned by digest
    policies.kyverno.io/category: Supply Chain
    policies.kyverno.io/severity: medium
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "SOC2:CC8.1 SSDF:PS.2"
spec:
  background: true
  rules:
    - name: digest-pinned
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "images must carry a digest"
        pattern:
          spec:
            containers:
              - image: "*@sha256:*"
YAML
run <<'CMD'
kubectl apply -f policies.yaml
kubectl get clusterpolicy -o custom-columns='NAME:.metadata.name,CONTROLS:.metadata.annotations.security\.example/controls'
CMD

echo '## step 30: two Pods that carry the baseline; the second is deliberate, an image from outside the approved registry'
cat > pods.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: ok
  namespace: p18-11-app
  labels:
    app.kubernetes.io/name: ok
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $CURL_IMAGE
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Pod
metadata:
  name: offlist
  namespace: p18-11-app
  labels:
    app.kubernetes.io/name: offlist
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $PAUSE_IMAGE
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 8Mi }
        limits: { memory: 16Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
run <<'CMD'
kubectl apply -f pods.yaml
kubectl -n p18-11-app wait --for=condition=Ready pod/ok pod/offlist --timeout=180s
CMD

echo '## step 31: the PolicyReports, once Kyverno has written them'
run <<'CMD'
wait_reports
kubectl get policyreport -n p18-11-app -o custom-columns='SCOPE:.scope.name,PASS:.summary.pass,FAIL:.summary.fail,WARN:.summary.warn,ERROR:.summary.error'
CMD

echo '## step 32: the failing result, as the report states it'
run <<'CMD'
kubectl get policyreport -n p18-11-app -o json | jq -r '.items[] as $r|$r.results[]?|select(.result=="fail")|"\($r.scope.kind)/\($r.scope.name) policy=\(.policy) rule=\(.rule) result=\(.result) severity=\(.severity // "-")"'
CMD

echo '## step 33: the reports joined to the control IDs on each policy'
kubectl get policyreport -n p18-11-app -o json > policyreports.json
kubectl get clusterpolicy -o json | jq '[.items[]|select(.metadata.name|startswith("p18-11-"))|{policy:.metadata.name,controls:(.metadata.annotations["security.example/controls"]|split(" "))}]' > policy-controls.json
jq -n --slurpfile pol policy-controls.json --slurpfile rep policyreports.json '
  [$pol[0][] as $p | {policy:$p.policy, controls:$p.controls,
    pass:([$rep[0].items[].results[]?|select(.policy==$p.policy and .result=="pass")]|length),
    fail:([$rep[0].items[].results[]?|select(.policy==$p.policy and .result=="fail")]|length)}]' > policy-evidence.json
run <<'CMD'
jq -r '.[]|"\(.policy)  pass=\(.pass) fail=\(.fail)  controls: \(.controls|join(" "))"' policy-evidence.json
CMD
tick

echo '## part 4: the evidence bundle'

echo '## step 34: scan state by image digest, for what runs in the lab namespace'
run <<'CMD'
kubectl -n p18-11-app get pod ok -o jsonpath='{.status.containerStatuses[0].imageID}{"\n"}'
IMG_ID=$(kubectl -n p18-11-app get pod ok -o jsonpath='{.status.containerStatuses[0].imageID}')
IMG_DIGEST=${IMG_ID#*@}
echo "digest: $IMG_DIGEST"
trivy image --quiet --scanners vuln --skip-java-db-update --image-src remote --format json --output trivy-image.json "docker.io/curlimages/curl@$IMG_DIGEST"
jq -r '[.Results[]?.Vulnerabilities[]?.Severity]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' trivy-image.json
trivy version --format json | jq -r '.VulnerabilityDB|"vulnerability database version \(.Version), updated \(.UpdatedAt)"'
CMD

echo '## step 35: the control map, with the SOC 2 and SSDF columns, and the evidence found for each row'
printf 'cis\ttopic\tsoc2\tssdf\tsource\tkey\n' > control-map.tsv
cat >> control-map.tsv <<'TSV'
1.1.1	API server manifest permissions	CC6.1	-	kube-bench	1.1.1
1.2.16	API server audit log path	CC7.2	-	kube-bench	1.2.16
4.1.1	kubelet service file permissions	CC6.1	-	kube-bench	4.1.1
5.1.6	service account tokens mounted only where needed	CC6.1	PW.9	kubescape	C-0190
5.2.2	privileged containers	CC6.1	PW.9	kyverno	p18-11-no-privileged
5.2.2	privileged containers, second tool	CC6.1	PW.9	prowler	5.2.2
5.2.7	root containers	CC6.1	PW.9	kyverno	p18-11-run-as-non-root
5.3.2	every namespace has a NetworkPolicy	CC6.6	PW.9	kubescape	C-0206
-	third-party images from an approved registry	CC6.8	PW.4	kyverno	p18-11-approved-registry
-	images pinned by digest	CC8.1	PS.2	kyverno	p18-11-digest-pinned
-	image vulnerability scan state	CC7.1	RV.1	trivy-image	curl
-	change approved before merge	CC8.1	PW.7	manual	branch-protection
TSV
: > control-evidence.tsv
while IFS=$'\t' read -r cis topic soc2 ssdf source key; do
  [ "$cis" = cis ] && continue
  case "$source" in
    kube-bench)  st=$(kb_status "$key"); file=kube-bench-cis-1.12.json ;;
    kubescape)   st=$(ks_status "$key"); file=kubescape-cis-1.12-nsa.json ;;
    kyverno)     st=$(jq -r --arg p "$key" '.[]|select(.policy==$p)|if .fail>0 then "fail" elif .pass>0 then "pass" else "no result" end' policy-evidence.json); file=policy-evidence.json ;;
    prowler)     st=$(pw_status "$key"); file=prowler-cis-1.12.csv ;;
    trivy-image) st=$(jq -r '[.Results[]?.Vulnerabilities[]?]|length|"\(.) findings"' trivy-image.json); file=trivy-image.json ;;
    *)           st="no evidence collected"; file="-" ;;
  esac
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$cis" "$topic" "$soc2" "$ssdf" "$source" "$st" "$file" >> control-evidence.tsv
done < control-map.tsv
run <<'CMD'
column -t -s "$(printf '\t')" control-evidence.tsv | cut -c1-150
echo
echo "rows with no evidence: $(awk -F'\t' '$6=="no evidence collected"' control-evidence.tsv | wc -l | tr -d ' ')"
CMD

echo '## step 36: the bundle, an index by control ID, and a checksum for every file'
mkdir -p bundle
cp kb-results.json bundle/kube-bench-cis-1.12.json
cp ks-cis.json bundle/kubescape-cis-1.12-nsa.json
cp trivy-nsa.json bundle/trivy-k8s-nsa-1.0.json
kubectl get clustercompliancereport -o json > bundle/trivy-operator-clustercompliancereports.json
cp policyreports.json policy-controls.json policy-evidence.json trivy-image.json trivy-pss.json control-map.tsv control-evidence.tsv bundle/
for f in pw-out/compliance/*cis_1.12_kubernetes*.csv; do [ -f "$f" ] && cp "$f" bundle/prowler-cis-1.12.csv; done
kubectl get pods -A -o json | jq '[.items[]|.metadata.namespace as $ns|.status.containerStatuses[]?|{namespace:$ns,image:.image,imageID:.imageID}]|unique' > bundle/images-running.json
jq -n --arg when "$(date -u +%FT%TZ)" --arg ctx "$ctx" \
  --arg k8s "$(kubectl get node -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}')" \
  --arg dbver "$(trivy version --format json | jq -r '.VulnerabilityDB.UpdatedAt')" \
  --rawfile map control-evidence.tsv '
  {schema:1, generated:$when, cluster:$ctx, kubernetes:$k8s, trivyDbUpdated:$dbver,
   tools:{"kube-bench":"0.16.0 cis-1.12", kubescape:"4.0.21", trivy:"0.76.1", kyverno:"chart 3.9.2", trivyOperator:"chart 0.38.1"},
   controls:([$map|split("\n")[]|select(length>0)|split("\t")|{cis:.[0],topic:.[1],soc2:.[2],ssdf:.[3],source:.[4],status:.[5],file:.[6]}])}' > bundle/index.json
(cd bundle && sha256sum ./* | grep -v 'SHA256SUMS' > SHA256SUMS)
run <<'CMD'
ls bundle | wc -l | xargs echo "files in the bundle:"
jq -r '"index: \(.controls|length) controls, cluster \(.cluster), kubernetes \(.kubernetes)"' bundle/index.json
jq -r '.controls[]|select(.soc2=="CC6.1")|"\(.cis) \(.status) \(.source)"' bundle/index.json
(cd bundle && sha256sum -c SHA256SUMS | grep -c ': OK$' | xargs echo "files whose checksum matches:")
CMD

echo '## step 37: push the bundle by digest to a local registry, with a retention date on it'
tar -czf evidence.tar.gz -C bundle .
retain=$(date -u -d '+2555 days' +%F 2>/dev/null || date -u -v+2555d +%F)
docker rm -f p18-11-registry >/dev/null 2>&1
docker run -d --name p18-11-registry -p 127.0.0.1:5000:5000 "$REG_IMAGE" >/dev/null
for i in $(seq 1 60); do curl -fsS -m 2 "http://$REG/v2/" >/dev/null 2>&1 && break; sleep 1; done
run <<CMD
oras push --plain-http $REG/evidence/bookstore:\$(date -u +%Y-%m-%d) --artifact-type application/vnd.example.evidence.bundle.v1+json \
  --annotation "security.example/retain-until=$retain" --annotation "security.example/cluster=$ctx" \
  evidence.tar.gz:application/gzip 2>&1 | grep -E 'Pushed|Digest'
CMD
D=$(oras manifest fetch --plain-http --descriptor "$REG/evidence/bookstore:$(date -u +%Y-%m-%d)" 2>/dev/null | jq -r .digest)
run <<'CMD'
echo "bundle digest recorded: ${D:0:19}..."
oras manifest fetch --plain-http "$REG/evidence/bookstore@$D" | jq -c '{artifactType, annotations, layers:[.layers[]|{mediaType,size}]}'
CMD

echo '## step 38: sign the digest with a throwaway key, and attest the index'
cat > signing-config.json <<'JSON'
{
  "mediaType": "application/vnd.dev.sigstore.signingconfig.v0.2+json",
  "caUrls": [],
  "oidcUrls": [],
  "rekorTlogUrls": [],
  "tsaUrls": []
}
JSON
run <<'CMD'
COSIGN_PASSWORD= cosign generate-key-pair
COSIGN_PASSWORD= cosign sign --yes --key cosign.key --signing-config=signing-config.json "$REG/evidence/bookstore@$D" 2>&1 | tail -2
COSIGN_PASSWORD= cosign attest --yes --key cosign.key --signing-config=signing-config.json --type https://security.example/evidence-index/v1 --predicate bundle/index.json "$REG/evidence/bookstore@$D" 2>&1 | tail -2
CMD

echo '## step 39: what hangs off the digest: the signature and the attestation'
run <<'CMD'
oras discover --plain-http "$REG/evidence/bookstore@$D" | sed 's/sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/sha256:\1.../g'
CMD

echo '## step 40: a bundle from an earlier period, a fixture dated in the past, and the retention sweep'
sweep() {
  local tag desc d ru st
  printf '%-12s %-20s %-12s %s\n' tag digest retain-until state
  for tag in $(oras repo tags --plain-http "$REG/evidence/bookstore" | grep -v '^sha256-' | sort); do
    desc=$(oras manifest fetch --plain-http --descriptor "$REG/evidence/bookstore:$tag")
    d=$(echo "$desc" | jq -r .digest)
    ru=$(oras manifest fetch --plain-http "$REG/evidence/bookstore@$d" | jq -r '.annotations["security.example/retain-until"]')
    st=hold; [[ "$ru" < "$(date -u +%F)" ]] && st="past retention, candidate for removal"
    printf '%-12s %-20s %-12s %s\n' "$tag" "${d:0:19}..." "$ru" "$st"
  done
}
run <<CMD
oras push --plain-http $REG/evidence/bookstore:2019-01-01 --artifact-type application/vnd.example.evidence.bundle.v1+json --annotation "security.example/retain-until=2019-02-01" evidence.tar.gz:application/gzip 2>&1 | grep Pushed
sweep
CMD

echo '## step 41: later, an auditor asks for the bundle by digest, verifies it, and reads it'
mkdir -p audit
run <<'CMD'
oras pull --plain-http -o audit "$REG/evidence/bookstore@$D" | tail -1
cosign verify --key cosign.pub --insecure-ignore-tlog "$REG/evidence/bookstore@$D" >verify.json 2>verify.err; echo "cosign verify exit=$?"
jq -r '.[0].critical.image."docker-manifest-digest"|.[0:19]' verify.json
cosign verify-attestation --key cosign.pub --insecure-ignore-tlog --type https://security.example/evidence-index/v1 "$REG/evidence/bookstore@$D" 2>/dev/null | jq -r '.payload' | base64 --decode | jq -r '.predicateType'
mkdir -p audit/unpacked && tar -xzf audit/evidence.tar.gz -C audit/unpacked
(cd audit/unpacked && sha256sum -c SHA256SUMS | grep -c ': OK$' | xargs echo "files whose checksum matches:")
CMD

echo '## step 42: the auditor asks which image ran, and what its scan state was'
run <<'CMD'
jq -r '.[]|select(.namespace=="p18-11-app")|"\(.namespace) \(.image|split("@")[0]) \(.imageID|split("@")[1]|.[0:19])..."' audit/unpacked/images-running.json | sort -u
jq -r '[.Results[]?.Vulnerabilities[]?.Severity]|group_by(.)|map("\(.[0])=\(length)")|join(" ")|if .=="" then "no findings" else . end' audit/unpacked/trivy-image.json
jq -r '"bundle generated \(.generated), vulnerability database updated \(.trivyDbUpdated)"' audit/unpacked/index.json
jq -r '.controls[]|select(.status=="no evidence collected")|"gap: \(.topic) (SOC 2 \(.soc2), SSDF \(.ssdf))"' audit/unpacked/index.json
jq -r '[.controls[]|select(.status|test("fail";"i"))]|group_by(.soc2)|.[]|"SOC 2 \(.[0].soc2): failing \(length), CIS ids \([.[].cis]|join(" "))"' audit/unpacked/index.json
CMD

echo '## step 43: deliberate, one byte changed in a file of the pulled bundle, and the checksums say so'
run <<'CMD'
printf ' ' >> audit/unpacked/kube-bench-cis-1.12.json
(cd audit/unpacked && sha256sum -c SHA256SUMS 2>&1 | grep -v ': OK$')
CMD
tick

echo '## lab complete'
note "kube-bench gate, kubescape, trivy k8s, Trivy Operator, Kyverno reports, evidence bundle and Prowler ran; see the transcript"
