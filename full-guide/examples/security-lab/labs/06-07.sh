#!/usr/bin/env bash
# Chapter 06.07: SLOs and error budgets. Tier A (kind).
#
# Parts 1 to 3 need no cluster. They download promtool (Prometheus 3.16.0),
# Sloth 0.16.0 and oslo 0.13.0 at pinned releases and check each download
# against the SHA-256 the release publishes. They then show the budget
# arithmetic, write the multi-window multi-burn-rate rules for the Bookstore
# catalog by hand and prove them with promtool unit tests (a fast burn pages, a
# spike that has ended stops paging, a slow burn only opens a ticket), show a
# request-based and a window-based SLI disagree on the same day, generate the
# same rules from a Sloth spec and run the same tests on them, and validate an
# OpenSLO file.
#
# Part 4 runs only against a kind cluster you own: the kubectl context must
# start with kind-. It creates two namespaces, p06-07-slo and p06-07-argo, both
# labelled restricted. In p06-07-slo it runs a synthetic exporter (the
# catalog's metric names, made-up traffic) and a Prometheus that loads the
# Sloth-generated rules, behind a default-deny NetworkPolicy. In p06-07-argo it
# installs the Argo Rollouts controller from a chart pinned by digest, and runs
# an AnalysisRun that reads the burn rate from that Prometheus: it passes while
# the exporter is healthy and fails while it serves 5 percent errors. The same
# errors fire the page alert. It deletes everything it created, including the
# five Argo Rollouts CustomResourceDefinitions it installed, and refuses to
# start the Argo part when those CRDs already exist.
#
# A kind node is a container on the machine that runs kind. The traffic is
# synthetic, so what the lab shows is the rule pipeline, not a real service.
# Nothing here reaches a cloud.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

# Run each line of stdin as its own command, printed the same way.
runl() { local l; while IFS= read -r l; do printf '%s\n' "$l" | run; done; }

# One line of the job summary. Diagnostics go to stderr, so the transcript on
# stdout holds only what ran.
SUMMARY=${LAB_SUMMARY:-/dev/null}
summary() { printf '%s\n' "$*" >> "$SUMMARY"; printf 'summary: %s\n' "$*" >&2; }
fail=0
check() { # check "what" cmd...: record a failed expectation
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then summary "ok: $what"; else summary "FAILED: $what"; fail=1; fi
}

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin
export PATH="$work/bin:$PATH"
have_cluster=0
have_argo=0
pf_pid=""

cleanup() {
  [ -n "$pf_pid" ] && kill "$pf_pid" >/dev/null 2>&1
  if [ "$have_cluster" = 1 ]; then
    if [ "$have_argo" = 1 ]; then
      helm uninstall p06-07-rollouts -n p06-07-argo >/dev/null 2>&1
      kubectl delete crd analysisruns.argoproj.io analysistemplates.argoproj.io clusteranalysistemplates.argoproj.io experiments.argoproj.io rollouts.argoproj.io --ignore-not-found --wait=false >/dev/null 2>&1
      kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/instance=p06-07-rollouts --ignore-not-found >/dev/null 2>&1
    fi
    kubectl delete ns p06-07-slo p06-07-argo --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Tools, each at a pinned release and checked against its published SHA-256.
# ---------------------------------------------------------------------------
os=$(uname -s | tr 'A-Z' 'a-z')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unsupported ;; esac
plat="$os-$arch"

PROM=3.16.0
SLOTH=v0.16.0
OSLO=0.13.0
case "$plat" in
  linux-amd64)  prom_sha=68727009472a2c02e1ff7f062fd5b3e637285bffc8fc2d340c76fb449d6e0f34
                sloth_sha=1cecaa50853abbb3669a928612b523df8174d258ea6f2a3c8f048e5fc5af90b2
                oslo_sha=9d428655f0a7bee0324aa38c3ce64e68316ee2b2277d61e6f5245c5a8fa2cecb ;;
  linux-arm64)  prom_sha=fd8571b8162f4020232d886f17340bcf92e1722985ae3b4c1d096157826c0fbe
                sloth_sha=7b570c465df3cc997e744dfcfcea83c3559bba6b12f4d6165994925419cbb41c
                oslo_sha=de21b3d0c0732456044cc0c0029e4c912f767e3ff85fd7d7d3c44d391595fe74 ;;
  darwin-arm64) prom_sha=f7c71b553316f822bdd860a3ea527ebefb2f8e944e5b7dfd419ae2653cf3ba01
                sloth_sha=d9ee5967fd412f6592a0c5aec35f7f9f1fc4a2726eb25414a11815ca78185aa9
                oslo_sha=6fd530148f2f570aa3d377ffd086c1eaf9396d03e498e876d60e97c05a635f15 ;;
  *) echo "no pinned tools for $plat" >&2; exit 2 ;;
esac

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# get_tool URL SUMS_URL FILE WANT: download FILE, fetch the release's checksum
# file, and require that the published line for FILE is the pinned hash and that
# the download hashes to it.
get_tool() {
  local url=$1 sums_url=$2 file=$3 want=$4 got
  curl -fsSL --retry 3 -o "$file" "$url" && curl -fsSL --retry 3 -o "$file.sums" "$sums_url" || { echo "$file: download failed"; return 1; }
  grep -qE "^$want  $file\$" "$file.sums" || { echo "$file: the published checksum file does not list the pinned hash"; return 1; }
  got=$(sha256 "$file")
  [ "$got" = "$want" ] || { echo "$file: sha256 mismatch ($got)"; return 1; }
  echo "$file: sha256 matches the release's published checksum"
}

echo '## step 1: download the tools at pinned releases and verify each SHA-256'
mkdir -p dl && cd dl || exit 1
get_tool "https://github.com/prometheus/prometheus/releases/download/v$PROM/prometheus-$PROM.$plat.tar.gz" \
  "https://github.com/prometheus/prometheus/releases/download/v$PROM/sha256sums.txt" "prometheus-$PROM.$plat.tar.gz" "$prom_sha" || exit 3
get_tool "https://github.com/slok/sloth/releases/download/$SLOTH/sloth-$plat" \
  "https://github.com/slok/sloth/releases/download/$SLOTH/checksums.txt" "sloth-$plat" "$sloth_sha" || exit 3
get_tool "https://github.com/OpenSLO/oslo/releases/download/v$OSLO/oslo-$OSLO-$plat" \
  "https://github.com/OpenSLO/oslo/releases/download/v$OSLO/oslo-$OSLO.sha256" "oslo-$OSLO-$plat" "$oslo_sha" || exit 3
tar -xzf "prometheus-$PROM.$plat.tar.gz" -C "$work/bin" --strip-components=1 "prometheus-$PROM.$plat/promtool" || exit 3
cp "sloth-$plat" "$work/bin/sloth" && cp "oslo-$OSLO-$plat" "$work/bin/oslo" && chmod +x "$work/bin/sloth" "$work/bin/oslo" || exit 3
cd "$work" || exit 1
echo

echo '## step 2: the tool versions'
runl <<'CMD'
promtool --version | head -1 | cut -d' ' -f1-3
sloth version; echo
oslo --version
CMD

# ---------------------------------------------------------------------------
echo '## part 1: budget arithmetic'
echo '## step 3: what each availability target allows in 30 days'
# 30 days = 43200 minutes. The catalog is assumed to serve 20 requests a second,
# 51840000 requests in 30 days.
run <<'CMD'
awk 'BEGIN {
  printf "%-8s %-22s %s\n", "SLO", "bad minutes in 30 days", "failed requests of 51840000"
  n = split("99 99.5 99.9 99.95 99.99", t, " ")
  for (i = 1; i <= n; i++) {
    b = (100 - t[i]) / 100
    printf "%-8s %-22.2f %.0f\n", t[i] "%", b * 43200, b * 51840000
  }
}'
CMD

echo '## step 4: burn rate, window and the share of a 30-day budget a window spends'
# budget spent = burn rate x window / period. The period is 720 hours.
run <<'CMD'
awk 'BEGIN {
  printf "%-10s %-8s %-18s %s\n", "burn rate", "window", "budget spent", "hours to spend it all"
  split("14.4 6 3 1", b, " "); split("1 6 24 72", w, " ")
  for (i = 1; i <= 4; i++)
    printf "%-10s %-8s %-18s %.0f\n", b[i], w[i] "h", sprintf("%.0f%%", b[i] * w[i] / 720 * 100), 720 / b[i]
  printf "\npage threshold on the error ratio, 99.9%% SLO: 14.4 x 0.001 = %.4f\n", 14.4 * 0.001
  printf "page threshold on the error ratio, 6 x 0.001 = %.3f\n", 6 * 0.001
}'
CMD

# ---------------------------------------------------------------------------
echo '## part 2: the rules written by hand, proved with promtool'
cat >hand.rules.yaml <<'YAML'
groups:
  - name: catalog-availability-sli
    rules:
      - record: catalog:sli_error:ratio_rate5m
        expr: |
          sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[5m]))
          / sum(rate(http_requests_total{handler!="metrics"}[5m]))
      - record: catalog:sli_error:ratio_rate30m
        expr: |
          sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[30m]))
          / sum(rate(http_requests_total{handler!="metrics"}[30m]))
      - record: catalog:sli_error:ratio_rate1h
        expr: |
          sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[1h]))
          / sum(rate(http_requests_total{handler!="metrics"}[1h]))
      - record: catalog:sli_error:ratio_rate6h
        expr: |
          sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[6h]))
          / sum(rate(http_requests_total{handler!="metrics"}[6h]))
      - record: catalog:sli_error:ratio_rate3d
        expr: |
          sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[3d]))
          / sum(rate(http_requests_total{handler!="metrics"}[3d]))
  - name: catalog-availability-alerts
    rules:
      - alert: CatalogBudgetBurnPage
        expr: |
          (catalog:sli_error:ratio_rate1h > (14.4 * 0.001)
           and catalog:sli_error:ratio_rate5m > (14.4 * 0.001))
          or
          (catalog:sli_error:ratio_rate6h > (6 * 0.001)
           and catalog:sli_error:ratio_rate30m > (6 * 0.001))
        labels:
          severity: page
          service: catalog
      - alert: CatalogBudgetBurnTicket
        expr: |
          catalog:sli_error:ratio_rate3d > (1 * 0.001)
          and catalog:sli_error:ratio_rate6h > (1 * 0.001)
        labels:
          severity: ticket
          service: catalog
YAML

echo '## step 5: promtool checks the rule file'
run <<'CMD'
promtool check rules hand.rules.yaml
CMD

# The scenarios. Traffic is 1000 requests a minute, sampled every minute.
#   fast burn:  3 days clean (4320 minutes), then 60 minutes at 5 percent
#               errors (a burn rate of 50), then 30 clean minutes.
#   slow burn:  0.2 percent errors for 3 days (a burn rate of 2).
H=4320
V=$((H * 1000))
good_a="0+1000x$H $((V + 950))+950x59 $((V + 950 * 60 + 1000))+1000x29"
bad_a="0+0x$H 50+50x59 3000+0x29"
t_fire="$((H + 58))m"
t_after="$((H + 90))m"

# scenario_tests RULES PAGE_ALERT PAGE_LABELS PAGE_ANNOTATIONS TICKET_ALERT TICKET_LABELS EXPR_1H EXPR_5M
scenario_tests() {
  local rules=$1 page=$2 plabels=$3 pannot=$4 ticket=$5 tlabels=$6 e1h=$7 e5m=$8
  cat <<EOF
rule_files:
  - $rules
evaluation_interval: 1m
tests:
  - name: fast burn at 5 percent errors, then recovery
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '$good_a'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '$bad_a'
    alert_rule_test:
      - eval_time: $t_fire
        alertname: $page
        exp_alerts:
          - exp_labels: $plabels
$pannot
      - eval_time: $t_after
        alertname: $page
        exp_alerts: $PAGE_AFTER
    promql_expr_test:
      - expr: count($e1h > 0.0144)
        eval_time: $t_after
        exp_samples:
          - value: 1
      - expr: count($e5m > 0.0144) or vector(0)
        eval_time: $t_after
        exp_samples:
          - value: 0
  - name: slow burn at 0.2 percent errors for three days
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '0+998x4320'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '0+2x4320'
    alert_rule_test:
      - eval_time: 4320m
        alertname: $page
        exp_alerts: []
      - eval_time: 4320m
        alertname: $ticket
        exp_alerts:
          - exp_labels: $tlabels
EOF
}
PAGE_AFTER='[]'

scenario_tests hand.rules.yaml CatalogBudgetBurnPage '{severity: page, service: catalog}' '' \
  CatalogBudgetBurnTicket '{severity: ticket, service: catalog}' \
  'catalog:sli_error:ratio_rate1h' 'catalog:sli_error:ratio_rate5m' >hand.test.yaml

echo '## step 6: promtool unit tests on three scenarios (see the comments in the lab script)'
echo '# fast burn: 5 percent errors for an hour after 3 clean days. The page alert fires at minute 58.'
echo '# 30 minutes after recovery the 1h ratio is still above 14.4 x 0.001, the 5m ratio is not, and the alert is gone.'
echo '# slow burn: 0.2 percent errors for 3 days. No page, one ticket.'
run <<'CMD'
promtool test rules hand.test.yaml
CMD
check "the hand-written rules pass the three scenarios" promtool test rules hand.test.yaml

echo '## step 7: a deliberate failure, the same test with a wrong expectation (the page alert expected 30 minutes after recovery)'
sed "s/exp_alerts: \[\]/exp_alerts: [{exp_labels: {severity: page, service: catalog}}]/" hand.test.yaml >hand-wrong.test.yaml
run <<'CMD'
promtool test rules hand-wrong.test.yaml 2>&1 | sed -n '1,3p'; echo "exit=${PIPESTATUS[0]}"
CMD

echo '## step 8: a request-based SLI and a window-based SLI on the same day'
# One day of 1440 minutes. 1000 requests a minute, except minutes 180 to 239,
# when 10 a minute arrive and every one fails. The catalog also refreshes its
# data every minute until minute 59, then stops.
cat >window.test.yaml <<'YAML'
evaluation_interval: 1m
tests:
  - name: request-based, window-based, freshness
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '0+1000x179 179000+0x60 179000+1000x1200'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '0+0x179 0+10x60 600+0x1200'
      - series: 'catalog_last_refresh_timestamp_seconds'
        values: '0+60x59 3540+0x30'
    promql_expr_test:
      # Request-based: failed requests over all requests in the day.
      - expr: round(sum(increase(http_requests_total{code=~"5.."}[1d])) / sum(increase(http_requests_total[1d])), 0.0001)
        eval_time: 1439m
        exp_samples:
          - value: 0.0004
      # Window-based: the share of one-minute windows whose error ratio is under 1 percent.
      - expr: round(avg_over_time((sum(rate(http_requests_total{code=~"5.."}[2m])) / sum(rate(http_requests_total[2m])) < bool 0.01)[1d:1m]), 0.01)
        eval_time: 1439m
        exp_samples:
          - value: 0.96
      # Freshness, window-based: the share of the last hour's minutes in which the data was under 300 seconds old.
      - expr: round(avg_over_time(((time() - catalog_last_refresh_timestamp_seconds) < bool 300)[1h:1m]), 0.01)
        eval_time: 89m
        exp_samples:
          - value: 0.57
YAML
run <<'CMD'
promtool test rules window.test.yaml
CMD
check "request-based 0.04 percent failed, window-based 96 percent good, freshness 57 percent" promtool test rules window.test.yaml

echo '## step 9: the error-budget policy trigger, the share of the 30-day budget spent'
cat >policy.rules.yaml <<'YAML'
groups:
  - name: catalog-budget-policy
    rules:
      - record: catalog:error_budget_spent:ratio
        expr: |
          (sum(increase(http_requests_total{handler!="metrics",code=~"5.."}[30d]))
           / sum(increase(http_requests_total{handler!="metrics"}[30d]))) / 0.001
      - alert: CatalogBudgetHalfSpent
        expr: catalog:error_budget_spent:ratio >= 0.5
        labels: {severity: ticket, policy: review-before-risky-change}
      - alert: CatalogBudgetSpent
        expr: catalog:error_budget_spent:ratio >= 1
        labels: {severity: page, policy: freeze-risky-change}
YAML
cat >policy.test.yaml <<'YAML'
rule_files:
  - policy.rules.yaml
evaluation_interval: 1h
tests:
  - name: 0.06 percent failed for 30 days, 60 percent of the budget
    interval: 1h
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '0+99940x720'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '0+60x720'
    alert_rule_test:
      - eval_time: 720h
        alertname: CatalogBudgetHalfSpent
        exp_alerts:
          - exp_labels: {severity: ticket, policy: review-before-risky-change}
      - eval_time: 720h
        alertname: CatalogBudgetSpent
        exp_alerts: []
  - name: 0.12 percent failed for 30 days, 120 percent of the budget
    interval: 1h
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '0+99880x720'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '0+120x720'
    alert_rule_test:
      - eval_time: 720h
        alertname: CatalogBudgetSpent
        exp_alerts:
          - exp_labels: {severity: page, policy: freeze-risky-change}
YAML
runl <<'CMD'
promtool check rules policy.rules.yaml
promtool test rules policy.test.yaml
CMD
check "the policy rules fire at 50 and 100 percent of the budget" promtool test rules policy.test.yaml

# ---------------------------------------------------------------------------
echo '## part 3: the same objectives as code, with Sloth'
cat >slo.yaml <<'YAML'
version: "prometheus/v1"
service: "bookstore-catalog"
labels:
  owner: "platform"
slos:
  - name: "availability"
    objective: 99.9
    description: "Share of catalog requests that do not fail with a 5xx."
    sli:
      events:
        error_query: sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[{{.window}}]))
        total_query: sum(rate(http_requests_total{handler!="metrics"}[{{.window}}]))
    alerting:
      name: CatalogAvailability
      labels:
        team: platform
      annotations:
        summary: "catalog availability budget is burning"
      page_alert:
        labels:
          severity: page
      ticket_alert:
        labels:
          severity: ticket
  - name: "latency"
    objective: 99
    description: "Share of catalog book requests served in 250 ms or less."
    sli:
      events:
        error_query: |
          sum(rate(http_request_duration_seconds_count{handler="books"}[{{.window}}]))
          -
          sum(rate(http_request_duration_seconds_bucket{handler="books",le="0.25"}[{{.window}}]))
        total_query: sum(rate(http_request_duration_seconds_count{handler="books"}[{{.window}}]))
    alerting:
      name: CatalogLatency
      labels:
        team: platform
      annotations:
        summary: "catalog latency budget is burning"
      page_alert:
        labels:
          severity: page
      ticket_alert:
        labels:
          severity: ticket
YAML

echo '## step 10: validate the spec and generate the rules'
runl <<'CMD'
sloth validate -i slo.yaml --no-log; echo "exit=$?"
sloth generate -i slo.yaml -o sloth.rules.yaml --no-log; echo "exit=$?"
promtool check rules sloth.rules.yaml
CMD

echo '## step 11: the windows and thresholds Sloth generated for the availability SLO'
runl <<'CMD'
grep -cE '^  - record: ' sloth.rules.yaml
grep -cE '^  - alert: ' sloth.rules.yaml
CMD
run <<'CMD'
awk '/alert: CatalogAvailability/ {a=1} /name: sloth-slo-sli-recordings-bookstore-catalog-latency/ {exit} a && /ratio_rate/ {w=$0; sub(/.*ratio_rate/, "", w); sub(/\{.*/, "", w); t=$0; sub(/.*> \(/, "", t); sub(/ \*.*/, "", t); print "window " w ", burn rate " t}' sloth.rules.yaml
CMD

# The same scenarios, now against the Sloth rules. The page and ticket alerts
# share one name and differ by label.
sl='{owner: platform, sloth_id: bookstore-catalog-availability, sloth_service: bookstore-catalog, sloth_slo: availability, team: platform'
page_annot="            exp_annotations: {summary: catalog availability budget is burning, title: \"(page) bookstore-catalog availability SLO error budget burn rate is too fast.\"}"
scenario_tests sloth.rules.yaml CatalogAvailability "$sl, severity: page, sloth_severity: page}" "$page_annot" \
  CatalogAvailability "$sl, severity: ticket, sloth_severity: ticket}" \
  'slo:sli_error:ratio_rate1h{sloth_slo="availability"}' 'slo:sli_error:ratio_rate5m{sloth_slo="availability"}' >sloth.test.yaml
# In the slow-burn scenario the page alert name is shared, so the "no page"
# expectation is the absence of the page labels; the ticket expectation carries
# the ticket annotations.
ticket_annot="$sl, severity: ticket, sloth_severity: ticket}"
# Rewrite the slow-burn block of the Sloth test: one alert name, ticket only.
awk -v tl="$ticket_annot" '
  /name: slow burn/ {slow=1}
  slow && /alert_rule_test:/ {
    print; print "      - eval_time: 4320m"; print "        alertname: CatalogAvailability"; print "        exp_alerts:"
    print "          - exp_labels: " tl
    print "            exp_annotations: {summary: catalog availability budget is burning, title: \"(ticket) bookstore-catalog availability SLO error budget burn rate is too fast.\"}"
    exit
  }
  {print}' sloth.test.yaml >sloth.test.tmp && mv sloth.test.tmp sloth.test.yaml

echo '## step 12: the same scenarios against the generated rules'
run <<'CMD'
promtool test rules sloth.test.yaml
CMD
check "the Sloth-generated rules pass the same scenarios" promtool test rules sloth.test.yaml

echo '## step 13: OpenSLO, the portable spec'
cat >openslo.yaml <<'YAML'
apiVersion: openslo/v1alpha
kind: SLO
metadata:
  name: catalog-availability
  displayName: Catalog availability
spec:
  service: bookstore-catalog
  description: Share of catalog requests that do not fail with a 5xx.
  budgetingMethod: Occurrences
  objectives:
    - displayName: Availability
      target: 0.999
      value: 1
      ratioMetrics:
        good:
          source: prometheus
          queryType: promql
          query: sum(rate(http_requests_total{handler!="metrics",code!~"5.."}[{{.window}}]))
        total:
          source: prometheus
          queryType: promql
          query: sum(rate(http_requests_total{handler!="metrics"}[{{.window}}]))
  timeWindows:
    - count: 30
      unit: Day
      isRolling: true
YAML
runl <<'CMD'
oslo validate -f openslo.yaml
sloth generate -i openslo.yaml -o openslo.rules.yaml --no-log
promtool check rules openslo.rules.yaml
grep -cE '^  - record: ' openslo.rules.yaml
grep -cE '^  - alert: ' openslo.rules.yaml
CMD

# ---------------------------------------------------------------------------
echo '## part 4: the burn-rate pipeline on a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "part 4 refused: kubectl context '$ctx' is not a kind cluster" >&2
     summary "parts 1 to 3 ran; part 4 needs a kind cluster (context '$ctx')"; exit 2 ;;
esac
have_cluster=1

gone_wait() {
  local i
  for i in $(seq 1 60); do
    [ "$(kubectl get ns p06-07-slo p06-07-argo --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && return 0
    sleep 5
  done
  return 1
}
echo '## step 14: no p06-07 namespace from an earlier run is left'
kubectl delete ns p06-07-slo p06-07-argo --ignore-not-found --wait=false >/dev/null 2>&1
if gone_wait; then echo 'none left'; else echo 'a p06-07 namespace is still terminating after 300 seconds; rerun later' >&2; exit 2; fi
echo
do_argo=1
if kubectl get crd analysisruns.argoproj.io >/dev/null 2>&1; then
  echo 'an Argo Rollouts CRD already exists on this cluster, so the gate part is skipped'
  do_argo=0
fi

cat >ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p06-07-slo
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: p06-07-argo
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
YAML

# A synthetic catalog: the same metric names as the Bookstore catalog, made-up
# traffic of 20 requests a second. Port 8080 serves /metrics. A control port on
# 127.0.0.1:8081, reachable only from inside the pod, sets the error ratio.
cat >exporter.py <<'PY'
import threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

RATE = 20
state = {"error_ratio": 0.0, "slow_ratio": 0.0}
lock = threading.Lock()
n = {"200": 0, "500": 0, "fast": 0, "slow": 0}
acc = {"err": 0.0, "slow": 0.0}
dur = {"sum": 0.0}

def tick():
    while True:
        time.sleep(1)
        with lock:
            acc["err"] += RATE * state["error_ratio"]
            acc["slow"] += RATE * state["slow_ratio"]
            e, s = int(acc["err"]), int(acc["slow"])
            acc["err"] -= e
            acc["slow"] -= s
            n["500"] += e
            n["200"] += RATE - e
            n["slow"] += s
            n["fast"] += RATE - s
            dur["sum"] += (RATE - s) * 0.05 + s * 0.4

class Metrics(BaseHTTPRequestHandler):
    def do_GET(self):
        with lock:
            total = n["fast"] + n["slow"]
            body = (
                '# TYPE http_requests_total counter\n'
                'http_requests_total{handler="books",code="200"} %d\n'
                'http_requests_total{handler="books",code="500"} %d\n'
                '# TYPE http_request_duration_seconds histogram\n'
                'http_request_duration_seconds_bucket{handler="books",le="0.1"} %d\n'
                'http_request_duration_seconds_bucket{handler="books",le="0.25"} %d\n'
                'http_request_duration_seconds_bucket{handler="books",le="0.5"} %d\n'
                'http_request_duration_seconds_bucket{handler="books",le="+Inf"} %d\n'
                'http_request_duration_seconds_sum{handler="books"} %f\n'
                'http_request_duration_seconds_count{handler="books"} %d\n'
                '# TYPE catalog_last_refresh_timestamp_seconds gauge\n'
                'catalog_last_refresh_timestamp_seconds %d\n'
            ) % (n["200"], n["500"], n["fast"], n["fast"], total, total, dur["sum"], total, int(time.time() // 30 * 30))
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.end_headers()
        self.wfile.write(body.encode())
    def log_message(self, *a):
        pass

class Control(BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        with lock:
            for k in state:
                if k in q:
                    state[k] = float(q[k][0])
            body = "error_ratio=%s slow_ratio=%s\n" % (state["error_ratio"], state["slow_ratio"])
        self.send_response(200)
        self.end_headers()
        self.wfile.write(body.encode())
    def log_message(self, *a):
        pass

threading.Thread(target=tick, daemon=True).start()
threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", 8081), Control).serve_forever, daemon=True).start()
ThreadingHTTPServer(("0.0.0.0", 8080), Metrics).serve_forever()
PY

cat >prometheus.yml <<'YAML'
global:
  scrape_interval: 5s
  evaluation_interval: 15s
rule_files:
  - /etc/rules/sloth.rules.yaml
scrape_configs:
  - job_name: catalog
    static_configs:
      - targets: ["exporter.p06-07-slo.svc.cluster.local:8080"]
YAML

cat >stack.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: exporter
  namespace: p06-07-slo
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: prometheus
  namespace: p06-07-slo
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: exporter
  namespace: p06-07-slo
spec:
  replicas: 1
  selector:
    matchLabels: {app: exporter}
  template:
    metadata:
      labels: {app: exporter}
    spec:
      serviceAccountName: exporter
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # python:3.13-slim
          command: ["python", "/app/exporter.py"]
          env:
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
          ports:
            - {name: metrics, containerPort: 8080}
          readinessProbe:
            httpGet: {path: /, port: metrics}
            periodSeconds: 5
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: app, mountPath: /app, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: app
          configMap:
            name: exporter-code
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: exporter
  namespace: p06-07-slo
spec:
  selector: {app: exporter}
  ports:
    - {name: metrics, port: 8080, targetPort: metrics}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: prometheus
  namespace: p06-07-slo
spec:
  replicas: 1
  selector:
    matchLabels: {app: prometheus}
  template:
    metadata:
      labels: {app: prometheus}
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: prometheus
          image: quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd # v3.16.0
          args:
            - --config.file=/etc/prometheus/prometheus.yml
            - --storage.tsdb.path=/prometheus
            - --storage.tsdb.retention.time=2h
          ports:
            - {name: web, containerPort: 9090}
          readinessProbe:
            httpGet: {path: /-/ready, port: web}
            periodSeconds: 5
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 100m, memory: 128Mi}
            limits: {memory: 512Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: rules, mountPath: /etc/rules, readOnly: true}
            - {name: data, mountPath: /prometheus}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: config
          configMap:
            name: prometheus-config
        - name: rules
          configMap:
            name: sloth-rules
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: prometheus
  namespace: p06-07-slo
spec:
  selector: {app: prometheus}
  ports:
    - {name: web, port: 9090, targetPort: web}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p06-07-slo
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: exporter-from-prometheus
  namespace: p06-07-slo
spec:
  podSelector:
    matchLabels: {app: exporter}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: prometheus}
      ports:
        - {protocol: TCP, port: 8080}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: prometheus-to-exporter-and-dns
  namespace: p06-07-slo
spec:
  podSelector:
    matchLabels: {app: prometheus}
  policyTypes: [Egress]
  egress:
    - to:
        - podSelector:
            matchLabels: {app: exporter}
      ports:
        - {protocol: TCP, port: 8080}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: prometheus-from-argo
  namespace: p06-07-slo
spec:
  podSelector:
    matchLabels: {app: prometheus}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-07-argo}
      ports:
        - {protocol: TCP, port: 9090}
YAML

echo '## step 15: namespaces at restricted, the synthetic catalog, and Prometheus loading the Sloth rules'
kubectl apply -f ns.yaml >/dev/null 2>&1
runl <<'CMD'
kubectl get ns p06-07-slo p06-07-argo -L pod-security.kubernetes.io/enforce
kubectl -n p06-07-slo create configmap exporter-code --from-file=exporter.py
kubectl -n p06-07-slo create configmap prometheus-config --from-file=prometheus.yml
kubectl -n p06-07-slo create configmap sloth-rules --from-file=sloth.rules.yaml
kubectl apply -f stack.yaml
kubectl -n p06-07-slo rollout status deploy/exporter --timeout=240s
kubectl -n p06-07-slo rollout status deploy/prometheus --timeout=240s
CMD
check "exporter and Prometheus rolled out" kubectl -n p06-07-slo wait --for=condition=Available deploy/exporter deploy/prometheus --timeout=5s

kubectl -n p06-07-slo port-forward svc/prometheus 19090:9090 >/dev/null 2>&1 &
pf_pid=$!
q() { curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode "query=$1"; }
val() { q "$1" | jq -r '.data.result[0].value[1] // "none"'; }
ctl() { kubectl -n p06-07-slo exec deploy/exporter -- python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:8081/set?$1').read().decode().strip())"; }
wait_for() { # wait_for SECONDS cmd...: poll once a second
  local t=$1 i; shift
  for i in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && { echo "$i"; return 0; }; sleep 1; done
  echo "timeout"; return 1
}
have_ratio() { [ "$(val 'slo:sli_error:ratio_rate5m{sloth_slo="availability"}')" != none ]; }
have_burn() { [ "$(val 'count(slo:current_burn_rate:ratio)')" = 2 ]; }
burn_high() { [ "$(val 'slo:current_burn_rate:ratio{sloth_slo="availability"} > bool 14.4')" = 1 ]; }

if [ "$do_argo" = 1 ]; then
  echo '## step 16: install the Argo Rollouts controller from a chart pinned by digest, in its own namespace'
  cat >argo-values.yaml <<'YAML'
fullnameOverride: p06-07-rollouts
installCRDs: true
controller:
  replicas: 1
  image:
    tag: "v1.10.1@sha256:fbcc4cf0a29da25d86230992b1dfdeadf30b6f1baa74ea7c9c98e3e580769396" # v1.10.1
  resources:
    requests:
      cpu: 50m
      memory: 64Mi
    limits:
      memory: 256Mi
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 999
  runAsGroup: 999
  seccompProfile:
    type: RuntimeDefault
YAML
  have_argo=1
  runl <<'CMD'
helm install p06-07-rollouts oci://ghcr.io/argoproj/argo-helm/argo-rollouts@sha256:09afe23380ec7f804221fb31471e0225cd6328586df2cff4da6093da62aab1ed -n p06-07-argo -f argo-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS):'
kubectl -n p06-07-argo get deploy p06-07-rollouts
CMD
  check "the Argo Rollouts controller is running" kubectl -n p06-07-argo wait --for=condition=Available deploy/p06-07-rollouts --timeout=5s
fi

echo '## step 17: wait for the first recorded error ratio and the burn rates, then read both SLOs'
echo "first ratio recorded after about $(wait_for 240 have_ratio) second(s)"
echo "both burn rates recorded after about $(wait_for 240 have_burn) second(s)"
# Let the healthy baseline run for 3 minutes before anything fails.
for i in $(seq 1 180); do sleep 1; done
echo
runl <<'CMD'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=slo:current_burn_rate:ratio' | jq -r '.data.result[] | [.metric.sloth_slo, .value[1]] | @tsv' | sort
curl -s http://127.0.0.1:19090/api/v1/alerts | jq '.data.alerts | length'
CMD

if [ "$do_argo" = 1 ]; then
  cat >gate.yaml <<'YAML'
apiVersion: argoproj.io/v1alpha1
kind: AnalysisRun
metadata:
  name: gate-healthy
  namespace: p06-07-slo
spec:
  metrics:
    - name: catalog-burn-rate-5m
      interval: 10s
      count: 3
      failureLimit: 0
      # Pass only while the 5-minute burn rate is below 1 (the budget is not
      # spent faster than it accrues) and the query returned a value.
      successCondition: len(result) > 0 && result[0] < 1
      provider:
        prometheus:
          address: http://prometheus.p06-07-slo.svc.cluster.local:9090
          query: |
            slo:current_burn_rate:ratio{sloth_id="bookstore-catalog-availability"}
YAML
  sed 's/gate-healthy/gate-burning/' gate.yaml >gate-burning.yaml
  cat >argo-netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p06-07-argo
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: controller-egress
  namespace: p06-07-argo
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: kube-system}
          podSelector:
            matchLabels: {k8s-app: kube-dns}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
    - to:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p06-07-slo}
          podSelector:
            matchLabels: {app: prometheus}
      ports:
        - {protocol: TCP, port: 9090}
    - to:
        - ipBlock: {cidr: 0.0.0.0/0}
      ports:
        - {protocol: TCP, port: 6443}
        - {protocol: TCP, port: 443}
YAML
  echo '## step 18: default-deny in the controller namespace, then the gate against a healthy service'
  runl <<'CMD'
kubectl apply -f argo-netpol.yaml
kubectl apply -f gate.yaml
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Successful analysisrun/gate-healthy --timeout=180s
kubectl -n p06-07-slo get analysisrun gate-healthy -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
CMD
  check "the gate passed while the service was healthy" test "$(kubectl -n p06-07-slo get analysisrun gate-healthy -o jsonpath='{.status.phase}')" = Successful
fi

if [ "$do_argo" = 1 ]; then
  # A gate on a series that does not exist: the query returns nothing, and the
  # condition len(result) > 0 turns that into a failure.
  sed -e 's/gate-healthy/gate-nodata/' -e 's/bookstore-catalog-availability/no-such-slo/' gate.yaml >gate-nodata.yaml
  echo '## step 18b: a deliberate failure, the gate on a series that does not exist'
  runl <<'CMD'
kubectl apply -f gate-nodata.yaml
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Failed analysisrun/gate-nodata --timeout=180s
kubectl -n p06-07-slo get analysisrun gate-nodata -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
CMD
  check "the gate failed closed on no data" test "$(kubectl -n p06-07-slo get analysisrun gate-nodata -o jsonpath='{.status.phase}')" = Failed
fi

echo '## step 19: the exporter starts failing 5 percent of its requests, a burn rate of 50'
runl <<'CMD'
ctl 'error_ratio=0.05'
CMD
t0=$(date +%s)
fired=$(wait_for 420 sh -c 'curl -s http://127.0.0.1:19090/api/v1/alerts | jq -e ".data.alerts[] | select(.labels.alertname==\"CatalogAvailability\" and .labels.severity==\"page\" and .state==\"firing\")"')
echo "the page alert was firing after about $(( $(date +%s) - t0 )) second(s) ($fired polls)"
echo "the 5-minute burn rate was above 14.4 after about $(wait_for 120 burn_high) second(s)"
echo
runl <<'CMD'
curl -s http://127.0.0.1:19090/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.severity, .state] | @tsv'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=slo:current_burn_rate:ratio{sloth_slo="availability"} > bool 14.4' | jq -r '.data.result[0].value[1]'
CMD
check "the page alert fired on a burn rate of 50" test "$fired" != timeout

if [ "$do_argo" = 1 ]; then
  echo '## step 20: the same gate while the budget burns'
  kubectl apply -f gate-burning.yaml >/dev/null 2>&1
  runl <<'CMD'
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Failed analysisrun/gate-burning --timeout=180s
kubectl -n p06-07-slo get analysisrun gate-burning -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
CMD
  check "the gate failed while the budget burned" test "$(kubectl -n p06-07-slo get analysisrun gate-burning -o jsonpath='{.status.phase}')" = Failed
fi

echo '## step 21: errors stop after five and a half minutes; the 5-minute window clears while the 1-hour window stays above its threshold'
while [ $(( $(date +%s) - t0 )) -lt 330 ]; do sleep 1; done
runl <<'CMD'
ctl 'error_ratio=0'
CMD
t1=$(date +%s)
short_clear() { [ "$(val 'count(slo:sli_error:ratio_rate5m{sloth_slo="availability"} > (14.4 * 0.001)) or vector(0)')" = 0 ]; }
cleared=$(wait_for 420 short_clear)
echo "the 5-minute error ratio was back under 14.4 x 0.001 after about $(( $(date +%s) - t1 )) second(s)"
echo
# Each query counts the series of one window that is above the threshold in the page rule.
runl <<'CMD'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate5m{sloth_slo="availability"} > (14.4 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate1h{sloth_slo="availability"} > (14.4 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate30m{sloth_slo="availability"} > (6 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate6h{sloth_slo="availability"} > (6 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
curl -s http://127.0.0.1:19090/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.severity, .state] | @tsv'
CMD
check "the 5-minute window cleared after the errors stopped" test "$cleared" != timeout

echo '## step 22: cleanup'
kill "$pf_pid" >/dev/null 2>&1; pf_pid=""
if [ "$have_argo" = 1 ]; then
  helm uninstall p06-07-rollouts -n p06-07-argo >/dev/null 2>&1
  kubectl delete crd analysisruns.argoproj.io analysistemplates.argoproj.io clusteranalysistemplates.argoproj.io experiments.argoproj.io rollouts.argoproj.io --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete clusterrole,clusterrolebinding -l app.kubernetes.io/instance=p06-07-rollouts --ignore-not-found >/dev/null 2>&1
  have_argo=0
fi
kubectl delete ns p06-07-slo p06-07-argo --ignore-not-found --wait=false >/dev/null 2>&1
echo 'namespaces and Argo Rollouts objects deleted'
summary "06-07 done, fail=$fail"
exit "$fail"
