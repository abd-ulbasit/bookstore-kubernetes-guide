#!/usr/bin/env bash
# Chapter 18.03: maturity, drivers and metrics. Tier A (kind).
#
# Run this ONLY against a kind cluster you own. Part 1 needs no cluster. Before
# Part 2 the script checks that the kubectl context starts with kind- and
# refuses to go on if it does not. Nothing here reaches a cloud. The
# workflow lab-on-runner.yml runs it on a GitHub Actions runner (4 vCPU, 16 GiB)
# with cluster=kind, which builds the cluster from
# kind/cluster-restricted-default.yaml.
#
# What it shows, in order:
#   Part 1 (no cluster needed)
#     1. helm, yq and promtool, each downloaded at a pinned release and checked
#        against the SHA-256 the release publishes. A tampered copy is refused
#        (deliberate).
#     2. A DSOMM scorecard of the Bookstore platform. The DSOMM model data is
#        pinned by SHA-256, every scorecard row is looked up in it, and a row
#        marked met must point at a file that holds a named string. Two broken
#        rows are refused (deliberate).
#     3. The exceptions registry as data: security/namespace-exceptions.yaml and
#        .trivyignore.yaml turned into one Prometheus sample per entry.
#     4. The PrometheusRule's rules checked and unit tested with promtool. A
#        broken rule and a test that expects the wrong thing both fail
#        (deliberate).
#   Part 2 (kind)
#     5. Kyverno and kube-prometheus-stack installed from charts whose SHA-256
#        matches the published index, each in its own restricted namespace;
#        a Pushgateway, the PrometheusRule and a Grafana dashboard.
#     6. Two small workloads under an Audit policy, the PolicyReport it writes,
#        and the same results as Prometheus series.
#     7. The registry pushed to Prometheus, a lapsed entry that makes the
#        expiry alert fire (deliberate), and the alert clearing.
#     8. The share of pods in namespaces labelled restricted, and the violation
#        count falling after a fix.
#     9. Time to fix by severity, MTTD, MTTR and the false-block rate, each
#        computed from a made-up ledger.
#    10. The dashboard, provisioned by Grafana, and each panel's query run
#        through Grafana.
#
# Namespaces created, all labelled restricted: p18-03-kyverno, p18-03-monitoring,
# p18-03-catalog and p18-03-orders. Cluster-scoped objects: a ClusterPolicy
# named p18-03-require-owner, plus what the two charts install (CRDs, webhook
# configurations, ClusterRoles). The script removes all of it at the end, and
# again from its exit trap if it stops early. Namespace removal can be slow on a
# busy control plane, so the script waits a bounded time.
#
# A kind node is a container on the machine that runs kind. The only Pods are
# the two charts' own and a busybox sleep in each workload namespace; no payload
# runs. The three ledgers in step 9 (findings, incidents, admission blocks) are
# made up for this lab. They have no CVE identifiers and say nothing about the
# Bookstore.
#
# The generated Grafana password is held in a shell variable and used only in
# curl calls whose status or JSON is printed. It is never printed.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

# One line of the job summary, on stderr and in the summary file. The
# transcript on stdout holds only what ran.
SUMMARY=${LAB_SUMMARY:-/dev/null}
fail=0
summary() { printf '%s\n' "$*" >> "$SUMMARY"; printf 'summary: %s\n' "$*" >&2; }
# check DESCRIPTION COMMAND...: record a pass or a failure for the exit code.
check() {
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then summary "ok: $d"; else summary "FAILED: $d"; fail=1; fi
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/security/namespace-exceptions.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

NS_ALL='p18-03-kyverno p18-03-monitoring p18-03-catalog p18-03-orders'
KYVERNO_CHART=3.9.2
KPS_CHART=92.16.1
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' # busybox:1.36
PUSHGW='quay.io/prometheus/pushgateway@sha256:91a56b89b97dd8a5e1e4fa8b5bbbd86dd57a87a2a3cee3a3ce3368b40ef158ef' # v1.11.4

# Pinned downloads. Each SHA-256 was read from the release's own published
# checksum file and is compared with that file again at run time.
HELM_V=v3.22.1
YQ_V=v4.54.3
PROM_V=3.16.0
DSOMM_TAG=v5.1.0
DSOMM_SHA=319f86d788484f03ac70e39ad1dfb31c09b54a90c38c73abeb6dc945beb68e55
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    plat=linux-amd64; yqp=linux_amd64
    HELM_SHA=896cf63684a42a723d61c980369d6e588330927deb13676ca0d85006dd6da0ea
    YQ_SHA=129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
    PROM_SHA=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34 ;;
  Darwin-arm64)
    plat=darwin-arm64; yqp=darwin_arm64
    HELM_SHA=e73da8a0b0d5193774fdff17ce6319c7436bb22ee229b45fd64f3c40368c753a
    YQ_SHA=a2aebb93b5bdcb61bb76f630e42a0ef6a3ee10842a6516cd7b9e4080786ec593
    PROM_SHA=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m): the pins cover linux-amd64 and darwin-arm64" >&2; exit 2 ;;
esac

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
# verify FILE PINNED: succeed only when the file's SHA-256 equals the pin.
verify() {
  local got; got=$(sha256_of "$1")
  if [ "$got" = "$2" ]; then echo "sha256 ok: $(basename "$1")  $got"; return 0; fi
  echo "sha256 MISMATCH: $(basename "$1")  expected $2  got $got  (refusing to use it)"; return 1
}
# Dates as Unix time. GNU date first, then BSD date.
# A UTC timestamp such as 2026-09-02T08:00:00Z as Unix time.
epoch_ts() { date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s; }
fmt_date() { date -u -d "@$1" +%F 2>/dev/null || date -u -r "$1" +%F; }
epoch() { date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%d "$1" +%s; }
# wait_until TRIES DELAY COMMAND...
wait_until() {
  local n=$1 d=$2 i; shift 2
  for i in $(seq 1 "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep "$d"; done
  return 1
}

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH"
have_cluster=0
PROM=http://127.0.0.1:19090
PGW=http://127.0.0.1:19091
GRAF=http://127.0.0.1:13000

# Remove everything the lab created. Safe to run twice.
teardown() {
  [ "$have_cluster" = 1 ] || return 0
  kubectl delete clusterpolicy p18-03-require-owner --ignore-not-found >/dev/null 2>&1
  kubectl delete ns p18-03-catalog p18-03-orders --ignore-not-found --wait=false >/dev/null 2>&1
  helm uninstall kps -n p18-03-monitoring --wait --timeout 3m >/dev/null 2>&1
  helm uninstall kyverno -n p18-03-kyverno --no-hooks --wait --timeout 3m >/dev/null 2>&1
  kubectl delete ns p18-03-monitoring p18-03-kyverno --ignore-not-found --wait=true --timeout=240s >/dev/null 2>&1
  kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -E 'kyverno|kps-admission' | xargs kubectl delete --ignore-not-found >/dev/null 2>&1
  kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|monitoring\.coreos\.com' | xargs kubectl delete --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -E '/(kps-|kyverno)' | xargs kubectl delete --ignore-not-found >/dev/null 2>&1
  kubectl delete ns p18-03-catalog p18-03-orders --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
}
cleanup() {
  # The port-forwards are this shell's background jobs.
  kill $(jobs -p) 2>/dev/null
  teardown
  rm -rf "$work"
}
trap cleanup EXIT

# ----------------------------------------------------------------------------
echo '## part 1: no cluster needed'
echo '## step 1: the tools, by pinned release and published SHA-256'

HELM_URL="https://get.helm.sh/helm-$HELM_V-$plat.tar.gz"
YQ_URL="https://github.com/mikefarah/yq/releases/download/$YQ_V/yq_$yqp"
PROM_URL="https://github.com/prometheus/prometheus/releases/download/v$PROM_V/prometheus-$PROM_V.$plat.tar.gz"
helm_pub=$(curl -fsSL "$HELM_URL.sha256sum" | cut -d' ' -f1)
yq_pub=$(curl -fsSL "https://github.com/mikefarah/yq/releases/download/$YQ_V/checksums" | awk -v n="yq_$yqp" '$1==n {print $19}')
prom_pub=$(curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v$PROM_V/sha256sums.txt" | awk -v n="prometheus-$PROM_V.$plat.tar.gz" '$2==n {print $1}')

run <<CMD
curl -fsSL -o helm.tgz $HELM_URL
echo "published: $helm_pub"
echo "pinned:    $HELM_SHA"
verify helm.tgz $helm_pub
CMD
run <<CMD
curl -fsSL -o yq $YQ_URL
echo "published: $yq_pub"
echo "pinned:    $YQ_SHA"
verify yq $yq_pub
CMD
run <<CMD
curl -fsSL -o prometheus.tgz $PROM_URL
echo "published: $prom_pub"
echo "pinned:    $PROM_SHA"
verify prometheus.tgz $prom_pub
CMD
check "helm, yq and promtool: published SHA-256 equals the pin" test "$helm_pub" = "$HELM_SHA" -a "$yq_pub" = "$YQ_SHA" -a "$prom_pub" = "$PROM_SHA"
check "helm archive matches its pin" test "$(sha256_of helm.tgz)" = "$HELM_SHA"
check "yq matches its pin" test "$(sha256_of yq)" = "$YQ_SHA"
check "prometheus archive matches its pin" test "$(sha256_of prometheus.tgz)" = "$PROM_SHA"
if [ "$(sha256_of helm.tgz)" = "$HELM_SHA" ] && [ "$(sha256_of yq)" = "$YQ_SHA" ] && [ "$(sha256_of prometheus.tgz)" = "$PROM_SHA" ]; then
  tar xzf helm.tgz -C bin --strip-components=1 "$plat/helm"
  tar xzf prometheus.tgz -C bin --strip-components=1 "prometheus-$PROM_V.$plat/promtool"
  cp yq bin/yq && chmod +x bin/yq
else
  echo "stopping: a download did not match its pin" >&2; exit 3
fi
run <<'CMD'
helm version --short
yq --version
promtool --version | head -1
CMD

echo '## step 1b: a tampered copy of the helm archive (deliberate): the check must refuse it'
run <<CMD
cp helm.tgz helm-tampered.tgz && printf 'x' >> helm-tampered.tgz
verify helm-tampered.tgz $HELM_SHA; echo "exit=\$?"
CMD

# ----------------------------------------------------------------------------
echo '## step 2: the DSOMM scorecard of the Bookstore platform'
DSOMM_URL="https://raw.githubusercontent.com/devsecopsmaturitymodel/DevSecOps-MaturityModel-data/$DSOMM_TAG/generated/model.yaml"
run <<CMD
curl -fsSL -o dsomm-model.yaml $DSOMM_URL
verify dsomm-model.yaml $DSOMM_SHA
CMD
if [ "$(sha256_of dsomm-model.yaml)" != "$DSOMM_SHA" ]; then echo "stopping: the DSOMM model does not match its pin" >&2; exit 3; fi
# The file holds two YAML documents: the meta block, then the model.
yq -o=json 'select(document_index==1)' dsomm-model.yaml > model.json
yq -o=json 'select(document_index==0) | .meta' dsomm-model.yaml > meta.json
jq -r 'to_entries[] | .key as $d | .value | to_entries[] | .key as $s | .value | to_entries[] | [.key, (.value.level|tostring), $d, $s] | @tsv' model.json > levels.tsv

run <<'CMD'
jq -r '"model data \(.version), released \(.released)"' meta.json
jq -r 'keys | join(", ")' model.json
wc -l < levels.tsv
cut -f2 levels.tsv | sort | uniq -c
CMD

# The scorecard. activity|now|target|evidence file|string the evidence file must
# hold. "now" is met, partial or none. Only a row marked met is checked against
# its evidence. A target of - means the platform does not aim for the activity
# in the next year. The rows are the activities the guide has evidence for or a
# plan for; they are not all of DSOMM.
cat > scorecard.txt <<'ROWS'
Defined build process|met|met|.github/workflows/bookstore-pipeline.yml|jobs:
Defined deployment process|met|met|full-guide/07-delivery/04-gitops-argocd.md|selfHeal
Automated deployment process|met|met|full-guide/07-delivery/04-gitops-argocd.md|automated:
A patch policy is defined|partial|met|full-guide/05-security/09-running-security-on-a-platform-team.md|Windows
Automated PRs for patches|partial|met|full-guide/examples/bookstore/ci/dependabot.yml|package-ecosystem
Conduction of simple threat modeling on technical level|met|met|full-guide/examples/bookstore/THREAT-MODEL.md|STRIDE
Test for stored secrets in code|met|met|.github/workflows/secret-scan.yml|gitleaks
Simple false positive treatment|met|met|.trivyignore.yaml|statement:
Treatment of defects with high or critical severity|partial|met|full-guide/05-security/09-running-security-on-a-platform-team.md|Triage
Centralized system logging|met|met|full-guide/06-production-readiness/02-logging.md|Loki
Simple system metrics|met|met|full-guide/06-production-readiness/01-observability-metrics.md|kube-state-metrics
Pinning of artifacts|met|met|docs/security-first-authoring.md|pinned by digest
SBOM of components|met|met|.github/workflows/bookstore-pipeline.yml|sbom
Containers are running as non-root|met|met|full-guide/examples/bookstore/kustomize/base/20-postgres-statefulset.yaml|runAsNonRoot: true
Software Composition Analysis (server side)|met|met|.github/workflows/bookstore-pipeline.yml|grype
Logging of security events|met|met|full-guide/05-security/08-audit-detection-and-incident-response.md|audit
Baseline Hardening of the environment|met|met|full-guide/05-security/06-control-plane-and-node-hardening.md|kube-bench
Test cluster deployment resources|met|met|full-guide/examples/bookstore/ci/kube-linter.yaml|checks
Visualized metrics|met|met|full-guide/06-production-readiness/01-observability-metrics.md|Grafana
Alerting|partial|met|full-guide/06-production-readiness/01-observability-metrics.md|PrometheusRule
Each team has a security champion|none|met|-|-
Number of vulnerabilities/severity|none|met|-|-
Patching mean time to resolution via PR|none|met|-|-
Exploit likelihood estimation|none|met|-|-
Signing of code|met|met|.github/workflows/bookstore-release.yml|cosign
Drift detection for deployed configuration|met|met|full-guide/07-delivery/04-gitops-argocd.md|selfHeal
Infrastructure as Code|met|met|full-guide/14-eks-in-production-a-to-z/01-terraform-state-in-production.md|terraform
Usage of security by default for components|met|met|docs/security-first-authoring.md|restricted
Static analysis for important server side components|met|met|.github/workflows/bookstore-pipeline.yml|semgrep
Block pushes containing secrets|none|met|-|-
SLA per criticality|none|met|-|-
Usage of a vulnerability management system|partial|met|full-guide/05-security/09-running-security-on-a-platform-team.md|Dependency-Track
Creation of threat modeling processes and standards|partial|met|full-guide/05-security/09-running-security-on-a-platform-team.md|Threat modelling as a habit
Fix rate per repo/product|none|-|-|-
Generation of response statistics|none|-|-|-
ROWS

# score FILE: look every row up in the model, check the evidence of every row
# marked met, print one line per row, and leave level, now, target in scores.tsv.
score() {
  local f=$1 rc=0 act now tgt ev needle info lv where st
  : > scores.tsv
  while IFS='|' read -r act now tgt ev needle; do
    [ -z "$act" ] && continue
    info=$(awk -F'\t' -v a="$act" '$1 == a {print $2 "\t" $3 "/" $4; exit}' levels.tsv)
    if [ -z "$info" ]; then echo "NOT A DSOMM ACTIVITY: $act"; rc=1; continue; fi
    lv=${info%%$'\t'*}; where=${info#*$'\t'}
    st=ok
    if [ "$now" = met ] && ! grep -qF -- "$needle" "$REPO/$ev" 2>/dev/null; then
      st="EVIDENCE MISSING: $ev"; rc=1
    fi
    printf 'L%s | %s | %s | %s -> %s | %s\n' "$lv" "$where" "$act" "$now" "$tgt" "$st"
    printf '%s\t%s\t%s\n' "$lv" "$now" "$tgt" >> scores.tsv
  done < "$f"
  return $rc
}
tally() {
  awk -F'\t' '{r[$1]++; if ($2=="met") m[$1]++; if ($3=="met") t[$1]++; if ($3=="met" && $2!="met") g[$1]++}
    END {for (l=1; l<=3; l++) printf "level %d: %d rows, %d met now, %d targeted, %d gaps to close\n", l, r[l], m[l], t[l], g[l]}' scores.tsv
}

echo '## step 2a: every row looked up in DSOMM and its evidence checked'
run <<'CMD'
score scorecard.txt | sort -t'|' -k1,1 -s
echo "exit=${PIPESTATUS[0]}"
CMD
run <<'CMD'
score scorecard.txt >/dev/null; tally
CMD
check "every scorecard row is a DSOMM activity and every met row has its evidence" score scorecard.txt
score scorecard.txt >/dev/null

echo '## step 2b: two broken rows (deliberate): a misspelt activity and a met row whose evidence string is absent'
cat > scorecard-broken.txt <<'ROWS'
Defined build proces|met|met|.github/workflows/bookstore-pipeline.yml|jobs:
Signing of code|met|met|.github/workflows/bookstore-release.yml|a string that is not in the file
ROWS
run <<'CMD'
score scorecard-broken.txt; echo "exit=$?"
CMD
score scorecard.txt >/dev/null

# ----------------------------------------------------------------------------
echo '## step 3: the exceptions registry as data'
NSREG="$REPO/security/namespace-exceptions.yaml"
TRIVYREG="$REPO/.trivyignore.yaml"
run <<'CMD'
cd "$REPO"
yq '.exceptions | length' security/namespace-exceptions.yaml
yq '.exceptions[].level' security/namespace-exceptions.yaml | sort | uniq -c
yq '.misconfigurations | length' .trivyignore.yaml
yq '[.misconfigurations[].id] | unique | length' .trivyignore.yaml
cd "$work"
CMD

# registry_metrics NAMESPACE_FILE TRIVY_FILE: one sample per entry, value the
# expiry date as Unix time. Every sample carries the same four labels.
registry_metrics() {
  echo '# HELP registry_exception_expires_timestamp_seconds Expiry date of one entry in the exceptions registry, as Unix time.'
  echo '# TYPE registry_exception_expires_timestamp_seconds gauge'
  yq -o=json '.exceptions' "$1" | jq -r 'to_entries[] | [.value.namespace, (.key|tostring), .value.level, .value.expires] | @tsv' |
    while IFS=$'\t' read -r id n level exp; do
      printf 'registry_exception_expires_timestamp_seconds{registry="namespace",id="%s",entry="%s",level="%s"} %s\n' "$id" "$n" "$level" "$(epoch "$exp")"
    done
  yq -o=json '.misconfigurations' "$2" | jq -r 'to_entries[] | [.value.id, (.key|tostring), .value.expired_at] | @tsv' |
    while IFS=$'\t' read -r id n exp; do
      printf 'registry_exception_expires_timestamp_seconds{registry="scanner",id="%s",entry="%s",level=""} %s\n' "$id" "$n" "$(epoch "$exp")"
    done
}
registry_metrics "$NSREG" "$TRIVYREG" > registry.prom
echo '## step 3b: one sample per entry'
run <<'CMD'
grep -c '^registry_exception' registry.prom
grep '^registry_exception' registry.prom | awk '/registry="namespace"/ && !a++ {print} /registry="scanner"/ && !b++ {print}'
echo "soonest expiry in the registry: $(fmt_date "$(awk '/^registry_exception/ {print $NF}' registry.prom | sort -n | head -1)")"
CMD

# ----------------------------------------------------------------------------
echo '## step 4: the rules, checked and unit tested before they run'
cat > rules-cr.yaml <<'YAML'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: security-metrics
  namespace: p18-03-monitoring
  labels:
    app.kubernetes.io/part-of: p18-03
spec:
  groups:
    - name: p18-03.exceptions
      rules:
        - record: security:exceptions_open:count
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds > bool time())
        - record: security:exceptions_expired:count
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time())
        - record: security:exceptions_days_to_expiry:min
          expr: (min by (registry) (registry_exception_expires_timestamp_seconds) - time()) / 86400
        - alert: SecurityExceptionExpired
          expr: sum by (registry) (registry_exception_expires_timestamp_seconds <= bool time()) > 0
          for: 1m
          labels:
            severity: warning
          annotations:
            summary: "{{ $labels.registry }} registry holds an exception past its expiry date"
        - alert: SecurityExceptionExpiresSoon
          expr: |
            count by (registry) (
              (registry_exception_expires_timestamp_seconds - time()) < 30 * 86400
              and registry_exception_expires_timestamp_seconds > time()
            ) > 0
          for: 1m
          labels:
            severity: info
          annotations:
            summary: "{{ $labels.registry }} registry has an exception that expires within 30 days"
    - name: p18-03.workloads
      rules:
        - record: security:workloads_restricted:ratio
          expr: |
            count(
              kube_pod_info{namespace!~"kube-system|kube-public|kube-node-lease|local-path-storage"}
              * on (namespace) group_left ()
              kube_namespace_labels{label_pod_security_kubernetes_io_enforce="restricted"}
            )
            /
            count(kube_pod_info{namespace!~"kube-system|kube-public|kube-node-lease|local-path-storage"})
        - record: security:workloads_restricted_all:ratio
          expr: |
            count(
              kube_pod_info
              * on (namespace) group_left ()
              kube_namespace_labels{label_pod_security_kubernetes_io_enforce="restricted"}
            )
            / count(kube_pod_info)
        - alert: WorkloadsBelowRestricted
          expr: security:workloads_restricted:ratio < 1
          for: 1m
          labels:
            severity: warning
          annotations:
            summary: "pods outside the exempt namespaces run in a namespace not labelled restricted"
    - name: p18-03.policy
      rules:
        - record: security:policy_violations:count
          expr: sum(kyverno_policyreport_summary{result="fail"}) or vector(0)
        - alert: PolicyViolationsRising
          expr: delta(security:policy_violations:count[10m]) > 0
          for: 1m
          labels:
            severity: warning
          annotations:
            summary: "the number of failing policy results grew in the last 10 minutes"
    - name: p18-03.findings
      rules:
        - record: security:time_to_fix_days:p50
          expr: quantile by (severity) (0.5, finding_time_to_fix_seconds) / 86400
        - record: security:time_to_fix_days:max
          expr: max by (severity) (finding_time_to_fix_seconds) / 86400
    - name: p18-03.response
      rules:
        - record: security:mttd_hours:avg
          expr: avg(security_incident_time_to_detect_seconds) / 3600
        - record: security:mttr_hours:avg
          expr: avg(security_incident_time_to_resolve_seconds) / 3600
        - record: security:false_block:ratio
          expr: sum(security_admission_blocks{outcome="false_positive"}) / sum(security_admission_blocks)
YAML
yq '.spec' rules-cr.yaml > rules.yaml

cat > rules-test.yaml <<'YAML'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - name: an expired entry fires after its for-duration, a distant one does not
    interval: 1m
    input_series:
      - series: 'registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="1",level="privileged"}'
        values: '60+0x10'
      - series: 'registry_exception_expires_timestamp_seconds{registry="scanner",id="KSV-0041",entry="1",level=""}'
        values: '100000000+0x10'
    alert_rule_test:
      - eval_time: 90s
        alertname: SecurityExceptionExpired
        exp_alerts: []
      - eval_time: 5m
        alertname: SecurityExceptionExpired
        exp_alerts:
          - exp_labels:
              severity: warning
              registry: namespace
            exp_annotations:
              summary: "namespace registry holds an exception past its expiry date"
    promql_expr_test:
      - expr: security:exceptions_expired:count
        eval_time: 5m
        exp_samples:
          - labels: 'security:exceptions_expired:count{registry="namespace"}'
            value: 1
          - labels: 'security:exceptions_expired:count{registry="scanner"}'
            value: 0
      - expr: security:exceptions_open:count
        eval_time: 5m
        exp_samples:
          - labels: 'security:exceptions_open:count{registry="namespace"}'
            value: 0
          - labels: 'security:exceptions_open:count{registry="scanner"}'
            value: 1
  - name: an entry ten days from its date fires the expires-soon alert
    interval: 1m
    input_series:
      - series: 'registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="1",level="privileged"}'
        values: '864300+0x10'
      - series: 'registry_exception_expires_timestamp_seconds{registry="scanner",id="KSV-0041",entry="1",level=""}'
        values: '100000000+0x10'
    alert_rule_test:
      - eval_time: 5m
        alertname: SecurityExceptionExpiresSoon
        exp_alerts:
          - exp_labels:
              severity: info
              registry: namespace
            exp_annotations:
              summary: "namespace registry has an exception that expires within 30 days"
      - eval_time: 5m
        alertname: SecurityExceptionExpired
        exp_alerts: []
  - name: the restricted share counts pods outside the exempt namespaces
    interval: 1m
    input_series:
      - series: 'kube_pod_info{namespace="shop",pod="a"}'
        values: '1+0x10'
      - series: 'kube_pod_info{namespace="shop",pod="b"}'
        values: '1+0x10'
      - series: 'kube_pod_info{namespace="legacy",pod="c"}'
        values: '1+0x10'
      - series: 'kube_pod_info{namespace="kube-system",pod="d"}'
        values: '1+0x10'
      - series: 'kube_namespace_labels{namespace="shop",label_pod_security_kubernetes_io_enforce="restricted"}'
        values: '1+0x10'
      - series: 'kube_namespace_labels{namespace="legacy",label_pod_security_kubernetes_io_enforce="baseline"}'
        values: '1+0x10'
      - series: 'kube_namespace_labels{namespace="kube-system"}'
        values: '1+0x10'
    promql_expr_test:
      - expr: security:workloads_restricted:ratio
        eval_time: 5m
        exp_samples:
          - labels: 'security:workloads_restricted:ratio'
            value: 0.6666666666666666
      - expr: security:workloads_restricted_all:ratio
        eval_time: 5m
        exp_samples:
          - labels: 'security:workloads_restricted_all:ratio'
            value: 0.5
    alert_rule_test:
      - eval_time: 5m
        alertname: WorkloadsBelowRestricted
        exp_alerts:
          - exp_labels:
              severity: warning
            exp_annotations:
              summary: "pods outside the exempt namespaces run in a namespace not labelled restricted"
  - name: a new failing result raises the violations alert, and it clears
    interval: 1m
    input_series:
      - series: 'kyverno_policyreport_summary{namespace="orders",report="r1",result="fail"}'
        values: '0 0 0 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1'
    alert_rule_test:
      - eval_time: 8m
        alertname: PolicyViolationsRising
        exp_alerts:
          - exp_labels:
              severity: warning
            exp_annotations:
              summary: "the number of failing policy results grew in the last 10 minutes"
      - eval_time: 20m
        alertname: PolicyViolationsRising
        exp_alerts: []
  - name: median time to fix by severity
    interval: 1m
    input_series:
      - series: 'finding_time_to_fix_seconds{severity="high",id="a"}'
        values: '86400+0x5'
      - series: 'finding_time_to_fix_seconds{severity="high",id="b"}'
        values: '259200+0x5'
      - series: 'finding_time_to_fix_seconds{severity="high",id="c"}'
        values: '172800+0x5'
    promql_expr_test:
      - expr: security:time_to_fix_days:p50
        eval_time: 3m
        exp_samples:
          - labels: 'security:time_to_fix_days:p50{severity="high"}'
            value: 2
  - name: detection and recovery times and the false-block rate
    interval: 1m
    input_series:
      - series: 'security_incident_time_to_detect_seconds{id="a"}'
        values: '3600+0x5'
      - series: 'security_incident_time_to_detect_seconds{id="b"}'
        values: '7200+0x5'
      - series: 'security_incident_time_to_detect_seconds{id="c"}'
        values: '10800+0x5'
      - series: 'security_incident_time_to_resolve_seconds{id="a"}'
        values: '7200+0x5'
      - series: 'security_incident_time_to_resolve_seconds{id="b"}'
        values: '14400+0x5'
      - series: 'security_admission_blocks{outcome="true_positive"}'
        values: '3+0x5'
      - series: 'security_admission_blocks{outcome="false_positive"}'
        values: '1+0x5'
    promql_expr_test:
      - expr: security:mttd_hours:avg
        eval_time: 3m
        exp_samples:
          - labels: 'security:mttd_hours:avg'
            value: 2
      - expr: security:mttr_hours:avg
        eval_time: 3m
        exp_samples:
          - labels: 'security:mttr_hours:avg'
            value: 3
      - expr: security:false_block:ratio
        eval_time: 3m
        exp_samples:
          - labels: 'security:false_block:ratio'
            value: 0.25
YAML

run <<'CMD'
promtool check rules rules.yaml
CMD
run <<'CMD'
promtool test rules rules-test.yaml
CMD
check "promtool check rules passes" promtool check rules rules.yaml
check "promtool unit tests pass" promtool test rules rules-test.yaml

echo '## step 4b: a rule with a broken expression (deliberate): the check must fail'
sed 's/ bool time())$/ bool time()/' rules.yaml > rules-broken.yaml
run <<'CMD'
promtool check rules rules-broken.yaml; echo "exit=$?"
CMD
check "promtool refuses the broken rule" sh -c '! promtool check rules rules-broken.yaml'

echo '## step 4c: a test that expects an alert the data does not support (deliberate): the test run must fail'
cat > rules-test-wrong.yaml <<'YAML'
rule_files:
  - rules.yaml
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: 'registry_exception_expires_timestamp_seconds{registry="namespace",id="falco",entry="1",level="privileged"}'
        values: '100000000+0x10'
    alert_rule_test:
      - eval_time: 5m
        alertname: SecurityExceptionExpired
        exp_alerts:
          - exp_labels:
              severity: warning
              registry: namespace
YAML
run <<'CMD'
promtool test rules rules-test-wrong.yaml 2>&1 | head -12; echo "exit=${PIPESTATUS[0]}"
CMD
check "promtool test fails when the expectation is wrong" sh -c '! promtool test rules rules-test-wrong.yaml'

# ----------------------------------------------------------------------------
echo '## part 2: a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "part 2 refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
# Refuse before anything is created. The teardown deletes the CRDs, webhook
# configurations and ClusterRoles of Kyverno and kube-prometheus-stack by name,
# so a cluster that already has either installed must not reach it.
found=$( { kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|monitoring\.coreos\.com'
           kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -E '/(kps-|kyverno)'
           kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -E 'kyverno|kps-admission'
         } | head -5 )
if [ -n "$found" ]; then
  echo "part 2 refused: this cluster already has Kyverno or Prometheus Operator objects, for example:" >&2
  echo "$found" >&2
  echo "the lab deletes the CRDs of both charts when it ends. Use a fresh kind cluster." >&2
  exit 2
fi
have_cluster=1
echo '## step 5: namespaces, Kyverno, kube-prometheus-stack, a Pushgateway, the rules and the dashboard'
echo '## step 5a: no p18-03 namespace from an earlier run is left'
kubectl delete ns $NS_ALL --ignore-not-found --wait=false >/dev/null 2>&1
left_ns() { kubectl get ns $NS_ALL --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' '; }
none_left() { [ "$(left_ns)" = 0 ]; }
if wait_until 60 5 none_left; then echo 'none left'; else echo 'a p18-03 namespace is still terminating after 300 seconds; rerun later' >&2; exit 2; fi
echo

echo '## step 5b: the namespaces, each labelled restricted before anything runs in it'
cat > namespaces.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-kyverno
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-monitoring
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-catalog
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p18-03-orders
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
run <<'CMD'
kubectl apply -f namespaces.yaml
kubectl get ns -l pod-security.kubernetes.io/enforce=restricted -o name | grep p18-03 | sort
CMD

echo '## step 5c: the charts, each downloaded and checked against the digest in its published index'
# fetch_chart REPO_INDEX_URL CHART VERSION FILE: download the chart archive the
# index names and compare its SHA-256 with the index's digest.
fetch_chart() {
  local idx=$1 chart=$2 ver=$3 out=$4 line url dig
  curl -fsSL -o "$out.index.yaml" "$idx" || return 1
  url=$(yq ".entries.\"$chart\"[] | select(.version == \"$ver\") | .urls[0]" "$out.index.yaml")
  dig=$(yq ".entries.\"$chart\"[] | select(.version == \"$ver\") | .digest" "$out.index.yaml")
  curl -fsSL -o "$out" "$url" || return 1
  echo "$dig" > "$out.digest"
  echo "index digest: $dig"
  verify "$out" "$dig"
}
run <<CMD
fetch_chart https://kyverno.github.io/kyverno/index.yaml kyverno $KYVERNO_CHART kyverno.tgz
fetch_chart https://prometheus-community.github.io/helm-charts/index.yaml kube-prometheus-stack $KPS_CHART kps.tgz
CMD
check "kyverno chart matches the published digest" test -s kyverno.tgz.digest -a "$(sha256_of kyverno.tgz)" = "$(cat kyverno.tgz.digest)"
check "kube-prometheus-stack chart matches the published digest" test -s kps.tgz.digest -a "$(sha256_of kps.tgz)" = "$(cat kps.tgz.digest)"
# Silent gate: the check lines above only set the exit status, so stop here
# before either chart is installed if one does not match the digest its index publishes.
{ [ -s kyverno.tgz.digest ] && [ "$(sha256_of kyverno.tgz)" = "$(cat kyverno.tgz.digest)" ] \
  && [ -s kps.tgz.digest ] && [ "$(sha256_of kps.tgz)" = "$(cat kps.tgz.digest)" ]; } \
  || { rm -f kyverno.tgz kps.tgz; echo "a chart does not match the digest its index publishes; stopping" >&2; exit 3; }
run <<'CMD'
helm show chart kyverno.tgz | grep -E '^(name|version|appVersion):'
helm show chart kps.tgz | grep -E '^(name|version|appVersion):'
CMD

echo '## step 5d: Kyverno, with the two controllers the lab needs'
run <<'CMD'
helm install kyverno kyverno.tgz --namespace p18-03-kyverno \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set backgroundController.enabled=false --set cleanupController.enabled=false \
  --set features.generateValidatingAdmissionPolicy.enabled=false \
  --set features.validatingAdmissionPolicyReports.enabled=false \
  --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|NAMESPACE)'
kubectl -n p18-03-kyverno get deploy --no-headers | awk '{print $1, $2}'
CMD
check "Kyverno is deployed" sh -c 'helm status kyverno -n p18-03-kyverno -o json | jq -e ".info.status == \"deployed\""'

echo '## step 5e: kube-prometheus-stack, with kube-state-metrics reading namespace labels and PolicyReports'
kubectl -n p18-03-monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin --from-literal=admin-password="$(openssl rand -base64 24)" >/dev/null 2>&1
cat > kps-values.yaml <<'YAML'
fullnameOverride: kps
defaultRules:
  create: false
alertmanager:
  enabled: false
nodeExporter:
  enabled: false
prometheus-node-exporter:
  enabled: false
kubeApiServer:
  enabled: false
kubelet:
  enabled: false
kubeControllerManager:
  enabled: false
kubeScheduler:
  enabled: false
kubeProxy:
  enabled: false
kubeEtcd:
  enabled: false
coreDns:
  enabled: false
grafana:
  admin:
    existingSecret: grafana-admin
  defaultDashboardsEnabled: false
prometheus:
  prometheusSpec:
    retention: 2h
    scrapeInterval: 15s
    evaluationInterval: 15s
    serviceMonitorSelectorNilUsesHelmValues: false
    ruleSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
kube-state-metrics:
  metricLabelsAllowlist:
    - "namespaces=[pod-security.kubernetes.io/enforce]"
  rbac:
    extraRules:
      - apiGroups: ["wgpolicyk8s.io"]
        resources: ["policyreports"]
        verbs: ["list", "watch"]
  customResourceState:
    enabled: true
    config:
      kind: CustomResourceStateMetrics
      spec:
        resources:
          - groupVersionKind:
              group: wgpolicyk8s.io
              version: v1alpha2
              kind: PolicyReport
            metricNamePrefix: kyverno_policyreport
            labelsFromPath:
              namespace: [metadata, namespace]
              report: [metadata, name]
            metrics:
              - name: summary
                help: "Results in a Kyverno PolicyReport, by result"
                each:
                  type: Gauge
                  gauge:
                    path: [summary]
                    labelFromKey: result
YAML
start=$(date +%s)
run <<'CMD'
helm install kps kps.tgz --namespace p18-03-monitoring --values kps-values.yaml \
  --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|NAMESPACE)'
CMD
echo "# install took $(( $(date +%s) - start )) seconds"
echo
check "kube-prometheus-stack is deployed" sh -c 'helm status kps -n p18-03-monitoring -o json | jq -e ".info.status == \"deployed\""'
prom_pod_exists() { kubectl -n p18-03-monitoring get pod prometheus-kps-prometheus-0 -o name; }
wait_until 60 5 prom_pod_exists
kubectl -n p18-03-monitoring wait --for=condition=Ready pod/prometheus-kps-prometheus-0 --timeout=300s >/dev/null 2>&1
run <<'CMD'
kubectl -n p18-03-monitoring get pods -o json | jq -r '.items[] | .metadata.ownerReferences[0] as $o | "\(if $o.kind == "ReplicaSet" then ($o.name | sub("-[0-9a-z]{9,10}$"; "")) else $o.name end) \(.status.phase)"' | sort
kubectl get events -A --field-selector reason=FailedCreate --no-headers | wc -l | tr -d ' '
CMD

echo '## step 5f: the Pushgateway, with the baseline, its own ServiceAccount and a NetworkPolicy'
cat > pushgateway.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
  labels:
    app: pushgateway
spec:
  replicas: 1
  selector:
    matchLabels:
      app: pushgateway
  template:
    metadata:
      labels:
        app: pushgateway
    spec:
      serviceAccountName: pushgateway
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pushgateway
          image: $PUSHGW
          ports:
            - name: http
              containerPort: 9091
          readinessProbe:
            httpGet:
              path: /-/ready
              port: http
          livenessProbe:
            httpGet:
              path: /-/healthy
              port: http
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
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
  labels:
    app: pushgateway
spec:
  selector:
    app: pushgateway
  ports:
    - name: http
      port: 9091
      targetPort: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
spec:
  podSelector:
    matchLabels:
      app: pushgateway
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: prometheus
      ports:
        - port: 9091
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: pushgateway
  namespace: p18-03-monitoring
spec:
  selector:
    matchLabels:
      app: pushgateway
  endpoints:
    - port: http
      interval: 15s
      honorLabels: true
YAML
run <<'CMD'
kubectl apply -f pushgateway.yaml
kubectl -n p18-03-monitoring rollout status deploy/pushgateway --timeout=180s
CMD

echo '## step 5g: the PrometheusRule'
run <<'CMD'
kubectl apply -f rules-cr.yaml
CMD

echo '## step 5h: the dashboard, as a ConfigMap that the Grafana sidecar loads'
cat > dashboard.json <<'JSON'
{
  "uid": "p18-03-security",
  "title": "Security metrics (18.03)",
  "schemaVersion": 39,
  "version": 1,
  "refresh": "30s",
  "time": { "from": "now-1h", "to": "now" },
  "panels": [
    { "id": 1, "type": "stat", "title": "Open exceptions",
      "gridPos": { "h": 4, "w": 6, "x": 0, "y": 0 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "sum(security:exceptions_open:count)" } ] },
    { "id": 2, "type": "stat", "title": "Expired exceptions",
      "gridPos": { "h": 4, "w": 6, "x": 6, "y": 0 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "sum(security:exceptions_expired:count)" } ] },
    { "id": 3, "type": "stat", "title": "Pods in namespaces labelled restricted",
      "gridPos": { "h": 4, "w": 6, "x": 12, "y": 0 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "fieldConfig": { "defaults": { "unit": "percentunit" }, "overrides": [] },
      "targets": [ { "refId": "A", "expr": "security:workloads_restricted:ratio" } ] },
    { "id": 4, "type": "stat", "title": "Days to the soonest expiry",
      "gridPos": { "h": 4, "w": 6, "x": 18, "y": 0 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "floor(min(security:exceptions_days_to_expiry:min))" } ] },
    { "id": 5, "type": "timeseries", "title": "Failing policy results",
      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 4 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "security:policy_violations:count" } ] },
    { "id": 6, "type": "bargauge", "title": "Median days to fix, by severity",
      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 4 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "security:time_to_fix_days:p50", "legendFormat": "{{severity}}" } ] },
    { "id": 7, "type": "stat", "title": "Mean hours to detect",
      "gridPos": { "h": 4, "w": 8, "x": 0, "y": 12 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "security:mttd_hours:avg" } ] },
    { "id": 8, "type": "stat", "title": "Mean hours to resolve, from detection",
      "gridPos": { "h": 4, "w": 8, "x": 8, "y": 12 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "targets": [ { "refId": "A", "expr": "security:mttr_hours:avg" } ] },
    { "id": 9, "type": "stat", "title": "False-block rate",
      "gridPos": { "h": 4, "w": 8, "x": 16, "y": 12 },
      "datasource": { "type": "prometheus", "uid": "prometheus" },
      "fieldConfig": { "defaults": { "unit": "percentunit" }, "overrides": [] },
      "targets": [ { "refId": "A", "expr": "security:false_block:ratio" } ] }
  ]
}
JSON
run <<'CMD'
jq -e '.panels | length' dashboard.json
kubectl -n p18-03-monitoring create configmap p18-03-security-dashboard --from-file=p18-03-security.json=dashboard.json
kubectl -n p18-03-monitoring label configmap p18-03-security-dashboard grafana_dashboard=1
CMD

# Port-forwards to the three services, held until the script exits.
kubectl -n p18-03-monitoring port-forward svc/kps-prometheus 19090:9090 >/dev/null 2>&1 &
kubectl -n p18-03-monitoring port-forward svc/pushgateway 19091:9091 >/dev/null 2>&1 &
kubectl -n p18-03-monitoring port-forward svc/kps-grafana 13000:80 >/dev/null 2>&1 &
prom_up() { curl -fsS "$PROM/-/ready"; }
pgw_up() { curl -fsS "$PGW/-/ready"; }
graf_up() { curl -fsS "$GRAF/api/health"; }
wait_until 30 2 prom_up; wait_until 30 2 pgw_up; wait_until 30 2 graf_up

# pq EXPR: run an instant query and print one line per series, labels first.
pq() {
  curl -fsS -G "$PROM/api/v1/query" --data-urlencode "query=$1" |
    jq -r '.data.result | sort_by(.metric|tojson)[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(","))\t\(.value[1])"' |
    awk -F'\t' '{printf "%s %s\n", ($1==""?"-":$1), $2}'
}
# rule_states: the state of every alerting rule of this lab.
rule_states() {
  curl -fsS "$PROM/api/v1/rules" |
    jq -r '.data.groups[] | select(.name | startswith("p18-03")) | .rules[] | select(.type=="alerting") | "\(.name) \(.state)"' | sort
}
# push FILE JOB: replace every metric in the Pushgateway group JOB with FILE.
push() { curl -sS -o /dev/null -w '%{http_code}\n' -X PUT --data-binary @"$1" "$PGW/metrics/job/$2"; }

echo '## step 5i: Prometheus has loaded the rules and scrapes the Pushgateway and kube-state-metrics'
rules_loaded() { curl -fsS "$PROM/api/v1/rules" | jq -e '[.data.groups[] | select(.name | startswith("p18-03"))] | length == 5'; }
targets_up() { curl -fsS "$PROM/api/v1/targets" | jq -e '[.data.activeTargets[] | select(.health=="up") | .labels.job] | (index("pushgateway") != null) and (index("kube-state-metrics") != null)'; }
wait_until 60 5 rules_loaded
wait_until 60 5 targets_up
run <<'CMD'
curl -fsS "$PROM/api/v1/rules" | jq -r '.data.groups[] | select(.name | startswith("p18-03")) | "\(.name) \(.rules | length) rules"' | sort
curl -fsS "$PROM/api/v1/targets" | jq -r '.data.activeTargets[] | select(.labels.job=="pushgateway" or .labels.job=="kube-state-metrics") | "\(.labels.job) \(.health)"' | sort
CMD
check "Prometheus loaded the five rule groups" rules_loaded
check "Prometheus scrapes the Pushgateway and kube-state-metrics" targets_up

# ----------------------------------------------------------------------------
echo '## step 6: two workloads under an Audit policy, and the PolicyReport'
cat > workloads.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p18-03-catalog
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-03-catalog
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog
  namespace: p18-03-catalog
spec:
  replicas: 1
  selector:
    matchLabels:
      app: catalog
  template:
    metadata:
      labels:
        app: catalog
        owner: team-catalog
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
          image: $BUSYBOX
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
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: orders
  namespace: p18-03-orders
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-03-orders
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: orders
  namespace: p18-03-orders
spec:
  replicas: 1
  selector:
    matchLabels:
      app: orders
  template:
    metadata:
      labels:
        app: orders
    spec:
      serviceAccountName: orders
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
          image: $BUSYBOX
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
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
YAML
cat > policy.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-03-require-owner
  annotations:
    pod-policies.kyverno.io/autogen-controllers: none
spec:
  background: true
  rules:
    - name: owner-label
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [p18-03-catalog, p18-03-orders]
      validate:
        failureAction: Audit
        message: "every Pod needs an owner label"
        pattern:
          metadata:
            labels:
              owner: "?*"
YAML
run <<'CMD'
kubectl apply -f policy.yaml
kubectl wait --for=condition=Ready clusterpolicy/p18-03-require-owner --timeout=120s
CMD
run <<'CMD'
kubectl apply -f workloads.yaml
kubectl -n p18-03-catalog rollout status deploy/catalog --timeout=180s
kubectl -n p18-03-orders rollout status deploy/orders --timeout=180s
CMD
fail_reports() { kubectl get policyreports -A -o json | jq -e '[.items[] | (.summary.fail // 0)] | add >= 1'; }
wait_until 60 5 fail_reports
echo '## step 6b: the PolicyReports, summed by namespace'
run <<'CMD'
kubectl get policyreports -A -o json | jq -r '[.items[] | {ns: .metadata.namespace, kind: .scope.kind, pass: (.summary.pass // 0), fail: (.summary.fail // 0)}] | group_by(.ns)[] | "\(.[0].ns) \(.[0].kind) pass=\(map(.pass) | add) fail=\(map(.fail) | add)"'
CMD
check "the orders Pod has a failing PolicyReport and the catalog Pod does not" sh -c 'kubectl -n p18-03-orders get policyreports -o json | jq -e "[.items[] | (.summary.fail // 0)] | add >= 1" && kubectl -n p18-03-catalog get policyreports -o json | jq -e "[.items[] | (.summary.fail // 0)] | add == 0"'

echo '## step 6c: the same results as Prometheus series, through kube-state-metrics'
ksm_fail() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=sum(kyverno_policyreport_summary{result="fail"})' | jq -r '.data.result[0].value[1] // "0"')" -ge 1 ]; }
wait_until 40 5 ksm_fail
run <<'CMD'
pq 'sum by (namespace, result) (kyverno_policyreport_summary{namespace=~"p18-03-.*", result=~"pass|fail"})'
CMD
check "Prometheus sees the failing result" ksm_fail

# ----------------------------------------------------------------------------
echo '## step 7: the registry in Prometheus, then a lapsed entry (deliberate)'
echo '## step 7a: push the real registry'
run <<'CMD'
push registry.prom registry_exceptions
CMD
reg_n=$(grep -c '^registry_exception' registry.prom)
reg_loaded() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=sum(security:exceptions_open:count)' | jq -r '.data.result[0].value[1] // "0"')" = "$reg_n" ]; }
wait_until 60 5 reg_loaded
run <<'CMD'
pq 'security:exceptions_open:count'
pq 'security:exceptions_expired:count'
pq 'floor(security:exceptions_days_to_expiry:min)'
rule_states | grep -E 'SecurityException'
CMD
check "every registry entry is open" reg_loaded

echo '## step 7b: a copy of the namespace registry with one entry past its date (deliberate)'
past=$(date -u -d '-10 days' +%F 2>/dev/null || date -u -v-10d +%F)
yq ".exceptions[0].expires = \"$past\"" "$NSREG" > ns-lapsed.yaml
registry_metrics ns-lapsed.yaml "$TRIVYREG" > registry-lapsed.prom
run <<CMD
yq '.exceptions[0] | .namespace + " expires " + .expires' ns-lapsed.yaml
push registry-lapsed.prom registry_exceptions
CMD
expired_firing() { rule_states | grep -q '^SecurityExceptionExpired firing'; }
wait_until 60 5 expired_firing
run <<'CMD'
pq 'security:exceptions_expired:count'
rule_states | grep -E 'SecurityException'
CMD
check "the expiry alert fires for the lapsed entry" expired_firing

echo '## step 7c: the real registry again, and the alert clears'
run <<'CMD'
push registry.prom registry_exceptions
CMD
expired_clear() { rule_states | grep -q '^SecurityExceptionExpired inactive'; }
wait_until 60 5 expired_clear
run <<'CMD'
rule_states | grep -E 'SecurityException'
CMD
check "the alert clears when the registry is whole again" expired_clear

# ----------------------------------------------------------------------------
echo '## step 8: the share of pods in namespaces labelled restricted'
share_ready() { [ -n "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=security:workloads_restricted:ratio' | jq -r '.data.result[0].value[1] // empty')" ]; }
wait_until 40 5 share_ready
run <<'CMD'
pq 'security:workloads_restricted:ratio'
pq 'security:workloads_restricted_all:ratio'
pq 'count by (namespace) (kube_pod_info) * on (namespace) group_left (label_pod_security_kubernetes_io_enforce) kube_namespace_labels'
CMD
share_is_one() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=security:workloads_restricted:ratio' | jq -r '.data.result[0].value[1]')" = 1 ]; }
check "every pod outside the exempt namespaces is in a namespace labelled restricted" share_is_one
run <<'CMD'
rule_states | grep WorkloadsBelowRestricted
CMD

echo '## step 8b: fix the owner label and watch the failing count fall'
run <<'CMD'
kubectl -n p18-03-orders patch deployment orders --type merge -p '{"spec":{"template":{"metadata":{"labels":{"owner":"team-orders"}}}}}'
kubectl -n p18-03-orders rollout status deploy/orders --timeout=180s
CMD
fixed() { kubectl get policyreports -A -o json | jq -e '[.items[] | (.summary.fail // 0)] | add == 0'; }
wait_until 60 5 fixed
violations_zero() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=security:policy_violations:count' | jq -r '.data.result[0].value[1]')" = 0 ]; }
wait_until 60 5 violations_zero
# The trend below must end at the fix. An earlier recording printed a trend that
# ended at 1 while the instant read was 0, so take "now" only once a range
# query that ends at "now" itself ends at 0 (the rules run once a minute).
range_ends_zero() {
  [ "$(curl -fsS -G "$PROM/api/v1/query_range" --data-urlencode 'query=security:policy_violations:count' --data-urlencode "start=$((now - 1800))" --data-urlencode "end=$now" --data-urlencode 'step=15' | jq -r '.data.result[0].values[-1][1]')" = 0 ]
}
trend_ends_zero() { now=$(date +%s); range_ends_zero; }
wait_until 40 5 trend_ends_zero
run <<CMD
kubectl get policyreports -A -o json | jq -r '[.items[] | {ns: .metadata.namespace, pass: (.summary.pass // 0), fail: (.summary.fail // 0)}] | group_by(.ns)[] | "\(.[0].ns) pass=\(map(.pass) | add) fail=\(map(.fail) | add)"'
pq 'security:policy_violations:count'
curl -fsS -G "$PROM/api/v1/query_range" --data-urlencode 'query=security:policy_violations:count' --data-urlencode "start=$((now - 1800))" --data-urlencode "end=$now" --data-urlencode 'step=15' | jq -r '[.data.result[0].values[][1]] | map(tonumber) | reduce .[] as \$v ([]; if length > 0 and .[-1] == \$v then . else . + [\$v] end) | map(tostring) | join(" then ")'
CMD
check "the failing count is back to zero after the fix" violations_zero
check "the trend ends at zero, at the time the command shows" range_ends_zero

# ----------------------------------------------------------------------------
echo '## step 9: time to fix, MTTD, MTTR and the false-block rate, from made-up ledgers'
cat > ledger.csv <<'CSV'
id,severity,opened,fixed
F-01,critical,2026-08-03,2026-08-04
F-02,critical,2026-09-14,2026-09-16
F-03,high,2026-08-10,2026-08-17
F-04,high,2026-08-24,2026-09-02
F-05,high,2026-10-05,2026-10-09
F-06,medium,2026-08-17,2026-09-18
F-07,medium,2026-09-07,2026-10-12
F-08,medium,2026-10-19,2026-11-02
F-09,low,2026-08-31,2026-10-30
F-10,low,2026-09-21,2026-11-20
CSV
{
  echo '# TYPE finding_time_to_fix_seconds gauge'
  tail -n +2 ledger.csv | while IFS=, read -r id sev opened fixed; do
    printf 'finding_time_to_fix_seconds{id="%s",severity="%s"} %s\n' "$id" "$sev" "$(( $(epoch "$fixed") - $(epoch "$opened") ))"
  done
} > ledger.prom
run <<'CMD'
head -3 ledger.csv
wc -l < ledger.csv
push ledger.prom findings_ledger
CMD
ttf_ready() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=count(security:time_to_fix_days:p50)' | jq -r '.data.result[0].value[1] // "0"')" = 4 ]; }
wait_until 40 5 ttf_ready
run <<'CMD'
pq 'security:time_to_fix_days:p50'
pq 'security:time_to_fix_days:max'
CMD
check "median time to fix is computed for four severities" ttf_ready

echo '## step 9b: incidents and admission blocks, from two more made-up ledgers'
cat > incidents.csv <<'CSV'
id,started,detected,resolved
I-01,2026-09-02T08:00:00Z,2026-09-02T14:00:00Z,2026-09-03T10:00:00Z
I-02,2026-10-11T22:00:00Z,2026-10-12T01:00:00Z,2026-10-12T09:00:00Z
I-03,2026-11-05T09:30:00Z,2026-11-05T09:50:00Z,2026-11-05T12:30:00Z
CSV
cat > blocks.csv <<'CSV'
id,policy,outcome
B-01,require-owner,true_positive
B-02,require-owner,true_positive
B-03,require-owner,false_positive
B-04,disallow-latest,true_positive
B-05,disallow-latest,true_positive
B-06,disallow-latest,true_positive
B-07,disallow-latest,false_positive
B-08,require-limits,true_positive
B-09,require-limits,true_positive
B-10,require-limits,true_positive
B-11,require-limits,true_positive
B-12,require-limits,false_positive
CSV
{
  echo '# TYPE security_incident_time_to_detect_seconds gauge'
  echo '# TYPE security_incident_time_to_resolve_seconds gauge'
  tail -n +2 incidents.csv | while IFS=, read -r id started detected resolved; do
    printf 'security_incident_time_to_detect_seconds{id="%s"} %s\n' "$id" "$(( $(epoch_ts "$detected") - $(epoch_ts "$started") ))"
    printf 'security_incident_time_to_resolve_seconds{id="%s"} %s\n' "$id" "$(( $(epoch_ts "$resolved") - $(epoch_ts "$detected") ))"
  done
} > incidents.prom
{
  echo '# TYPE security_admission_blocks gauge'
  tail -n +2 blocks.csv | cut -d, -f3 | sort | uniq -c | while read -r n outcome; do
    printf 'security_admission_blocks{outcome="%s"} %s\n' "$outcome" "$n"
  done
} > blocks.prom
run <<'CMD'
cat incidents.csv
push incidents.prom incidents_ledger
cat blocks.prom
push blocks.prom blocks_ledger
CMD
resp_ready() { [ "$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=count({__name__=~"security:(mttd_hours:avg|mttr_hours:avg|false_block:ratio)"})' | jq -r '.data.result[0].value[1] // "0"')" = 3 ]; }
wait_until 40 5 resp_ready
run <<'CMD'
pq 'security:mttd_hours:avg'
pq 'security:mttr_hours:avg'
pq 'security:false_block:ratio'
CMD
check "MTTD, MTTR and the false-block rate are computed" resp_ready

# ----------------------------------------------------------------------------
echo '## step 10: the dashboard in Grafana'
GPW=$(kubectl -n p18-03-monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)
dash_loaded() { curl -fsS -u "admin:$GPW" "$GRAF/api/dashboards/uid/p18-03-security" | jq -e '.dashboard.title'; }
wait_until 60 5 dash_loaded
# gq EXPR: run a panel's query through Grafana's own query API.
gq() {
  jq -n --arg e "$1" '{queries: [{refId: "A", datasource: {type: "prometheus", uid: "prometheus"}, expr: $e, instant: true, range: false}], from: "now-5m", to: "now"}' |
    curl -fsS -u "admin:$GPW" -H 'Content-Type: application/json' -d @- "$GRAF/api/ds/query" |
    jq -c '[.results.A.frames[]? | [(.schema.fields[1].labels // {}), .data.values[1][-1]]]'
}
run <<'CMD'
curl -fsS -u "admin:$GPW" "$GRAF/api/dashboards/uid/p18-03-security" | jq -r '"\(.dashboard.title): \(.dashboard.panels | length) panels"'
curl -s -o /dev/null -w 'without credentials: HTTP %{http_code}\n' "$GRAF/api/dashboards/uid/p18-03-security"
CMD
run <<'CMD'
jq -r '.panels[] | [.title, .targets[0].expr] | @tsv' dashboard.json | while IFS=$'\t' read -r title expr; do
  echo "$title"
  echo "  $(gq "$expr")"
done
CMD
check "Grafana loaded the dashboard" dash_loaded

# ----------------------------------------------------------------------------
echo '## step 11: cleanup'
kill $(jobs -p) 2>/dev/null
run <<'CMD'
teardown
kubectl get ns --no-headers | awk '{print $1}' | grep -c '^p18-03-'
kubectl get crd --no-headers | awk '{print $1}' | grep -cE 'kyverno\.io|wgpolicyk8s\.io|monitoring\.coreos\.com'
kubectl get clusterpolicy 2>&1 | head -2
CMD
have_cluster=0

echo '## lab complete'
if [ "$fail" = 0 ]; then summary "every check passed"; else summary "some checks failed"; fi
exit "$fail"
