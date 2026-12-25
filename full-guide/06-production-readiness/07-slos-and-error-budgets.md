# SLOs and error budgets

> Pick SLIs for the Bookstore catalog, turn a target into a budget, alert on
> how fast the budget burns with exact windows, keep the objectives as code
> and gate a rollout on them. The lab proves the rules with promtool unit
> tests and runs the pipeline on kind.

**Estimated time:** ~30 min read · ~25 min hands-on (the lab is scripted, and
the whole run took 15 min 25 s on the runner)

**Prerequisites:** [Part 06 ch.01](01-observability-metrics.md): the RED
queries and the metric names the catalog exports ·
[Part 06 ch.05](05-reliability-and-disruptions.md): the budget sketch this
chapter makes real ·
[Part 07 ch.05](../07-delivery/05-progressive-delivery.md): Argo Rollouts and
AnalysisRun · [Part 02 ch.06](../02-networking/06-network-policies.md):
default-deny, used for the lab's namespaces ·
[Part 01 ch.01](../01-core-workloads/01-pods.md): the baseline the lab's pods
carry

**You'll know after this:**

- pick an availability, a latency and a freshness SLI, and say what counts
  as good for each
- choose between a request-based and a window-based SLI, and read the
  difference in a number
- compute a budget and a burn rate, and the two page thresholds for a 99.9
  percent SLO
- write the multi-window, multi-burn-rate rule and prove it with
  `promtool test rules`
- generate the same rules from a Sloth spec, and say what OpenSLO does and
  does not carry today
- wire a rollout gate to the recorded burn rate and make it fail closed

<!-- tags: slo, error-budget, burn-rate, alerting, sloth, openslo, promtool, argo-rollouts, prometheus -->

## Why this exists

[Part 06 ch.01](01-observability-metrics.md) ends with an alert on a 5
percent error ratio held for ten minutes. It is a fair first alert with two
problems. It fires late, after ten minutes of damage. And it is blunt: a
burst short enough to stay under the `for` clause never pages, and a slow
leak that never reaches 5 percent never pages either, even when it spends
the month's budget in a few days.

An SLO changes the question. Instead of "is the error ratio high right now",
it asks "how fast are we spending the budget we agreed to spend". The answer
is a burn rate. A burn rate can be paged on, ticketed on, and tied to a
release decision.

Two chapters already say "SLO" in a paragraph. [Part 06 ch.05][c0605] has an
ASCII sketch of a budget, and [Part 13 ch.09][c1309] has a sidebar on
burn-rate alerts. Neither says how to pick the SLI, which window to use, who
decides when the budget is gone, or how a release gate learns that it is.
This chapter is what those two point to. It replaces neither.

It does four things. It picks SLIs from the catalog's own metrics. It writes
the page and ticket rules with exact windows and proves them with
[promtool 3.16.0][promtool-rel]. It writes the objectives as a
[Sloth v0.16.0][sloth-rel] spec and generates the same rules. Then it reuses
the recorded burn rate as an Argo Rollouts gate, so a release stops while the
budget is burning.

## Mental model

Six terms, each one a step up from the last:

- **SLI.** A ratio of good events to total events. The SRE Workbook defines
  it as "the number of good events divided by the total number of events"
  and keeps the outcome you care about separate from the way you measure it
  ([Implementing SLOs][wb-impl]).
- **SLO.** The target for that SLI over a window. The lab uses 99.9 percent
  over 30 days.
- **Budget.** What the target leaves. At 99.9 percent, the other 0.1 percent
  of events may fail.
- **Burn rate.** How fast the budget is being spent, relative to the window.
  A burn rate of 1 spends the budget exactly over the period. Budget spent
  is burn rate x window / period. Over a 720 hour period, 14.4 for one hour
  spends 2 percent of the budget, and 6 for six hours spends 5 percent. Lab
  step 4 does the same sums.
- **Policy.** What people do when the budget runs low or runs out. The SRE
  Workbook's example halts all changes and releases "other than P0 issues or
  security fixes" until the service is back within its SLO
  ([Error budget policy][wb-policy]).
- **Gate.** A check in the delivery path that reads the SLI and refuses to
  continue. A gate enforces a policy. It does not decide one.

An alert needs two windows. A long window shows that the burn is real, and a
short window shows that it is still happening. The Workbook's guideline is
"to make the short window 1/12 the duration of the long window"
([Alerting on SLOs][wb-alert]). A page means someone has to act now. A
ticket means a slow leak goes into the queue, where it is still visible the
next working day. Both tiers need their two windows to agree before they
fire, so one bad minute does not wake anyone.

## Threats and controls

The threats here belong to the SLO practice. Each one is a way the number
stops meaning what it says, or a way the rule stops being the rule you
reviewed.

| Threat | Control taught here | Shown | Goes deeper |
|---|---|---|---|
| Gate passes on no data | `len(result) > 0` | Step 18b | [15.06][c1506] |
| Blip pages, leak does not | Two windows, ticket tier | Steps 6, 12 | Here |
| Policy nobody enforces | Rules, owner, date | Step 9 | [05.09][c0509] |
| Rules edited out of band | SLO as reviewed code | Steps 10-12 | Here |
| Metrics open to anything | Default-deny, named allows (see 06.01) | Not here | [06.01][c0601] |

The first row is the one that bites most often. A query that returns an
empty vector gives an empty list, and a check that only looks for failure has
nothing to fail on. The guide's own gate in [15.06][c1506] already carries
`len(result) > 0`. Step 18b of the lab runs the burn-rate gate against a
series that does not exist and shows it ending `Failed []`. That is a
deliberate failure, labelled as one where it runs.

The middle rows are tested offline. Steps 6 and 12 run the same three
scenarios against the hand-written rules and the Sloth-generated rules: a
fast burn, a spike that ends, and a slow burn. Both sets must pass. Step 9
computes the share of the 30-day budget that is spent, the number a policy
trigger reads. Steps 10 to 12 validate the spec, generate the rules from it
and test the generated output, so every rule traces back to a spec a
reviewer can read.

The last row is a pointer, not a taught control: this chapter does not show
it working, and the default-deny claim rests on the
[Kubernetes NetworkPolicy documentation][k8s-netpol]. In the lab the
exporter and Prometheus sit under a default-deny NetworkPolicy with three
explicit allows, and the Argo controller's namespace has its own default-deny
with an egress allow. The scrape and the gate's query work through those
rules, so the allowed paths are shown working. The lab never sends a request
that is denied. Do not read that row as proof that a stranger cannot query
your metrics. [Part 06 ch.01][c0601] shows a throwaway pod refused at the
metrics endpoint, and on your own cluster you should send one request from
outside the allow list and watch it fail.

## Diagrams

### From SLI to gate (Mermaid)

One SLO, followed from the metric to the two things that act on it: an alert
and a release gate.

```mermaid
flowchart LR
  A["Metrics<br/>http_requests_total<br/>http_request_duration_seconds"] --> B["SLI<br/>good events / valid events"]
  B --> C["SLO target<br/>99.9% over 30 days"]
  C --> D["Error budget<br/>43.2 bad minutes<br/>or 51,840 failed requests"]
  B --> R["Recorded ratio<br/>one rule per window"]
  R --> E["Burn rate rules<br/>long and short window"]
  E --> F["Page or ticket"]
  R --> G["Budget spent"]
  D --> G
  G --> H["Policy action"]
  R --> I["Recorded burn rate"]
  I --> J["Release gate<br/>AnalysisRun"]
```

Each arrow is a decision. The metric fixes what counts as an event, and the
SLI fixes which events are good. The target turns that ratio into a budget.
The recorded ratio, one rule per window, feeds three readers: the burn-rate
alerts that page or ticket, the budget-spent rule that a policy reads, and
the recorded burn rate that the gate reads. The gate is where the budget
changes what happens to a release.

### A window that hides and a window that shows (ASCII)

The same bad minutes can look fine or look bad, depending on the window that
measures them.

```text
errors per minute, one column per minute

minute   1   2   3   4   5   6   7   8   9  ...
errors   .   .   .   #   #   #   #   #   .  ...
                     \_______________/
                      a five-minute spike

window A: 30 days, the whole month as one ratio
|<----------------------- 30 days ------------------------>|
  five bad minutes out of 43,200 barely move the ratio.
  The window hides the spike.

window B: five minutes, sliding along the time line
|<-5m->|
     |<-5m->|
          |<-5m->|          <- the window that covers the spike is bad
  A short window shows the spike while it is inside the window.
```

[Part 06 ch.05][c0605] sketches the budget itself. It is linked here, not
redrawn. The point to keep is that a long window answers "how much budget is
gone" and a short window answers "is this happening now". An alert needs
both answers.

## Choosing SLIs for the Bookstore

The SRE Workbook separates an SLI specification, "the assessment of service
outcome that you think matters to users, independent of how it is measured",
from its implementation ([Implementing SLOs][wb-impl]). The specification is
a sentence. The implementation is a query. This section gives both for three
SLIs on the catalog.

The catalog exports `http_requests_total`, labelled by `handler` and `code`,
and `http_request_duration_seconds`, a histogram built with
`prometheus.DefBuckets`
([`main.go`](../examples/bookstore/app/catalog/main.go#L51-L60)). Two of the
three SLIs use those. The third needs a metric the catalog does not export.

| SLI | Valid event | Good event |
|---|---|---|
| Availability | Any request except the metrics scrape and probes | Not a 5xx |
| Latency | Any request in the duration histogram | At or under 250 ms |
| Freshness | Each minute of the window | Data under 300 s old |

### Availability

A scrape of the metrics endpoint is not traffic a user sent, so it stays out
of the denominator: `handler!="metrics"`. The bad events are the 5xx
responses, `code=~"5.."`. A 4xx is not bad here, because a 404 for a book
that does not exist is the service doing its job. That is a choice, and a
rate limiter that answers 429 to real users might make you choose again.
Write the choice into the SLI specification where a reviewer will see it.

```promql
sum(rate(http_requests_total{handler!="metrics",code=~"5.."}[5m]))
/ sum(rate(http_requests_total{handler!="metrics"}[5m]))
```

That is the error ratio over five minutes. The SLI is one minus it.

The filter needs a caution. The real catalog does not instrument `/metrics`:
it registers `promhttp.Handler()` outside the instrumented handlers
([`main.go`](../examples/bookstore/app/catalog/main.go#L97-L100)), so
`handler="metrics"` never exists and `handler!="metrics"` excludes nothing.
The catalog does instrument `healthz` and `readyz`. Those are kubelet probes,
not user traffic, and a 503 from `readyz` during a drain would count as a bad
event. On the real catalog select `handler="books"`, as the latency SLI does,
or use `handler!~"metrics|healthz|readyz"`. The lab's `!="metrics"` is a guard
that its synthetic exporter, which has only `handler="books"`, never trips.

### Latency

A latency SLI is a threshold on a histogram: the share of requests at or
under the threshold. The `le` label of a bucket is its upper bound in
seconds. The catalog's buckets come from `prometheus.DefBuckets`, so
`le="0.25"` and `le="0.5"` exist and 300 ms does not. A threshold has to be
a bucket boundary, because the histogram cannot say how many requests fell
under 300 ms. If the objective says 300 ms, change the objective to 250 ms
or 500 ms, or add a bucket to the service. That is a decision about the SLO,
not a query fix.

The error count is the total count minus the count in the 250 ms bucket:

```promql
sum(rate(http_request_duration_seconds_count{handler="books"}[5m]))
-
sum(rate(http_request_duration_seconds_bucket{handler="books",le="0.25"}[5m]))
```

What is left is the requests slower than 250 ms.

### Freshness

Freshness has no request events to count. It is a gauge,
`catalog_last_refresh_timestamp_seconds`, that holds the time of the last
refresh. A minute is good while
`time() - catalog_last_refresh_timestamp_seconds` is under 300, that is,
while the data is under five minutes old. It is window-based by nature,
which the next section explains.

The Bookstore catalog does not export this gauge. The lab's synthetic
exporter does, so the freshness figure in the lab comes from that exporter
and not from the real service. This chapter marks the gauge as the metric to
add. Step 8 proves the expression in promtool only: after a refresh stalls,
0.57 of the last hour's minutes were fresh. The cluster in Part 4 holds
minutes of data, so freshness is not run on live data.

## Request-based or window-based

There are two ways to count an SLI, and Google Cloud Monitoring names them.

- **Request-based.** "good service is measured by counting atomic units of
  service". The SLI is good requests divided by all requests.
- **Window-based.** Good service is measured by "counting the number of time
  periods, or windows" in which a goodness criterion was met. The SLI is good
  windows divided by all windows.

The same page gives an example of a window-based SLO: "The 95th percentile
latency metric is less than 100 ms for at least 99% of 10-minute windows"
([SLO monitoring][gcp-slo]).

The two can disagree on the same data. Step 8 builds one synthetic day of
1,440 minutes. The catalog serves 1,000 requests a minute, except for an
hour when 10 requests a minute arrive and every one of them fails. It also
refreshes its data every minute until minute 59 and then stops. The test
file asks three questions of it.

```yaml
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
      # Window-based: each minute, judged on its trailing 2-minute error ratio, the share of minutes under 1 percent.
      - expr: round(avg_over_time((sum(rate(http_requests_total{code=~"5.."}[2m])) / sum(rate(http_requests_total[2m])) < bool 0.01)[1d:1m]), 0.01)
        eval_time: 1439m
        exp_samples:
          - value: 0.96
      # Freshness, window-based: the share of the last hour's minutes in which the data was under 300 seconds old.
      - expr: round(avg_over_time(((time() - catalog_last_refresh_timestamp_seconds) < bool 300)[1h:1m]), 0.01)
        eval_time: 89m
        exp_samples:
          - value: 0.57
```

The input series use promtool's `a+bxn` notation, which the "How it works"
section explains. The hour of failures is the middle segment of each
`http_requests_total` series: the 200 counter stops, and the 500 counter
climbs by 10 a minute.

On that day the request-based error ratio is 0.0004, which is 0.04 percent
of requests. Against a 99.9 percent target the budget is 0.001, so the
request-based SLI passes with room to spare. The window-based share of good
minutes, each judged on its trailing 2-minute error ratio, is 0.96. That is 4 percent of the minutes not good, so a
window-based target above 96 percent fails on that day, whatever the request
ratio says. The data is the same, and only the unit changed.

Each method hides something. The request-based SLI weights a busy minute more
than a quiet one, so an hour with almost no traffic barely moves it, even
though every request in that hour failed. The window-based SLI gives every
minute the same weight, so it feels that hour fully, but it says nothing
about how many users were in it. Use a request-based SLI where the service
counts events, as for availability and latency. Use a window-based SLI where
there is nothing to count, as for freshness, or where the quiet hours matter
as much as the busy ones.

## The arithmetic of a budget

A 30-day window has 43,200 minutes. At 20 requests a second, the rate the
lab's synthetic catalog serves, it has 51,840,000 requests. The budget is one
minus the target, applied to either count. Step 3 prints it for five
availability targets:

| SLO | Bad minutes in 30 days | Failed requests of 51,840,000 |
|---|---|---|
| 99% | 432 | 518,400 |
| 99.5% | 216 | 259,200 |
| 99.9% | 43.2 | 51,840 |
| 99.95% | 21.6 | 25,920 |
| 99.99% | 4.32 | 5,184 |

Each extra nine cuts the budget by a factor of ten. Pick the target the
users need and the team can staff, not the biggest one.

### Burn rate

A burn rate is the error ratio divided by the budget fraction, which is one
minus the SLO. For a 99.9 percent SLO the budget fraction is 0.001, so an
error ratio of 0.0144 is a burn rate of 14.4. A burn rate of 1 spends the
whole budget in exactly the period.

The share of the 30-day budget that a window spends is the burn rate times
the window, divided by the period of 720 hours. The hours to spend the whole
budget at a given rate are 720 divided by the burn rate. Step 4 prints four
pairs. Three are rows of the Workbook's table below, and the 3 over 24 hours
is the extra row in Sloth's defaults:

| Burn rate | Window | Budget spent | Hours to spend it all |
|---|---|---|---|
| 14.4 | 1 h | 2% | 50 |
| 6 | 6 h | 5% | 120 |
| 3 | 24 h | 10% | 240 |
| 1 | 72 h | 10% | 720 |

Read it as a set of trades. At 14.4 the whole budget is gone in 50 hours, so
the alert has to fire within the hour. At 1 it takes 720 hours, so a ticket
the next working day costs little. The page thresholds on the error ratio
are the burn rate times 0.001, which is 0.0144 for 14.4 and 0.006 for 6.

The [Part 13 ch.09][c1309] sidebar pages on 5 percent of the budget in one
hour. By the same formula that is a burn rate of 36, which is 0.05 x 720 / 1.
The rows above are the Workbook's, which page at 2 percent in an hour. Both
are choices about how much of the budget you are willing to spend before a
human looks.

## Burn-rate alerts with exact windows

The SRE Workbook's recommended parameters for a 99.9 percent SLO combine each
burn rate with a long and a short window (table 5-8, [Alerting on
SLOs][wb-alert]):

| Severity | Burn rate | Long window | Short window | Budget spent |
|---|---|---|---|---|
| Page | 14.4 | 1 h | 5 min | 2% |
| Page | 6 | 6 h | 30 min | 5% |
| Ticket | 1 | 3 d | 6 h | 10% |

Every short window is 1/12 of its long window, which is the Workbook's
guideline. Sloth's default 30-day window set carries one more row than the
Workbook's three, a ticket at burn rate 3 over 1 day and 2 hours, and cites
the Workbook for the numbers ([`google-30d.yaml`][sloth-30d] at v0.16.0).
Step 11 prints all four rows from the generated file.

### The rule file

The hand-written rules for the catalog have two groups. The first records
the error ratio over five windows. The second holds the page and the ticket.
This is the whole file, `hand.rules.yaml`, as the lab writes it.

```yaml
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
```

Each recording rule is a `sum(rate(...)) / sum(rate(...))`. The `sum` removes
the `handler`, `code` and pod labels, so each rule yields one series for the
whole catalog, and the ratio of two sums is the true error ratio. A ratio of
per-pod ratios would weight a quiet pod the same as a busy one. The `rate`
window is the only thing that differs between the five rules.

There is one recording rule per window for a reason. The alert expression
reads them as plain series, so it stays short, a dashboard can plot the same
series, and Prometheus computes each window once instead of once per reader.

Inside the page rule, `and` joins the two windows of one row, and `or`
joins the rows. A row is true only while its long and its short window are
both above the threshold. The page is true when either row is. Compare the
thresholds with the table in the previous section: 14.4 x 0.001 is 0.0144,
and 6 x 0.001 is 0.006. The ticket rule has one row, 1 x 0.001 over 3 days
and 6 hours.

None of the rules has a `for:` clause. The windows are the delay. The
alert in [Part 06 ch.01][c0601] needs `for: 10m` because it reads a single
five-minute ratio, so a blip would page without it. These rules read two
windows that must agree, so adding a `for:` would only delay a page that
the windows have already confirmed.

### Why two windows

A long window alone keeps paging after recovery. With only the 1 hour ratio,
the ratio stays above the threshold until enough of the spike has slid out of
the window, so the page keeps firing after the errors have stopped. A short
window alone pages on a blip, because five minutes of errors can come from
one bad deploy of one pod and heal on their own.

The two together page when both are true: the burn has lasted long enough to
matter, and it has not stopped. When the errors stop, the short window
clears first and the alert goes quiet, even though the long window stays
above the threshold for a while. The test in the next section shows that
exact moment, and step 21 of the lab shows it on a cluster.

### Proof with promtool

`promtool check rules` confirms that every rule parses. It does not say what
the rules compute. `promtool test rules` does: it feeds synthetic series
through the rules and checks the alerts at chosen times. The lab's script
generates the test file below. It is printed in full.

```yaml
rule_files:
  - hand.rules.yaml
evaluation_interval: 1m
tests:
  - name: fast burn at 5 percent errors, then recovery
    interval: 1m
    input_series:
      - series: 'http_requests_total{handler="books",code="200"}'
        values: '0+1000x4320 4320950+950x59 4378000+1000x29'
      - series: 'http_requests_total{handler="books",code="500"}'
        values: '0+0x4320 50+50x59 3000+0x29'
    alert_rule_test:
      - eval_time: 4378m
        alertname: CatalogBudgetBurnPage
        exp_alerts:
          - exp_labels: {severity: page, service: catalog}

      - eval_time: 4410m
        alertname: CatalogBudgetBurnPage
        exp_alerts: []
    promql_expr_test:
      - expr: count(catalog:sli_error:ratio_rate1h > 0.0144)
        eval_time: 4410m
        exp_samples:
          - value: 1
      - expr: count(catalog:sli_error:ratio_rate5m > 0.0144) or vector(0)
        eval_time: 4410m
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
        alertname: CatalogBudgetBurnPage
        exp_alerts: []
      - eval_time: 4320m
        alertname: CatalogBudgetBurnTicket
        exp_alerts:
          - exp_labels: {severity: ticket, service: catalog}
```

Traffic is 1,000 requests a minute, sampled once a minute. There are two
scenarios and three claims.

- **Fast burn.** Three clean days, 4,320 minutes, then an hour at 5 percent
  errors, which is a burn rate of 50. The test expects the page alert to be
  firing at 4,378 minutes, 58 minutes into the errors.
- **A spike that ended.** 30 minutes after the errors stop, at 4,410
  minutes, the page is expected not to be firing. The two expression checks
  say why: the 1 hour ratio is still above 0.0144 (the count is 1), and
  the 5 minute ratio is not (the count is 0). Row one has lost its short
  window. Row two has lost its short window too, because the 30 minute
  window is by now clean.
- **Slow burn.** 0.2 percent errors for three days is a burn rate of 2. The
  test expects no page and one ticket. A burn rate of 2 is far under the page
  thresholds, and over the ticket's 1.

A test that cannot fail proves nothing. Step 7 of the lab is a deliberate
failure: it copies the test, changes every empty `exp_alerts: []` into an
expectation that the page is firing, and runs it. promtool must fail it and
exit 1. The exit code is the signal a CI job uses to stop.

### What the tickets are for

The ticket tier catches what the page tier is built to miss. A leak at burn
rate 1 to 3 never crosses the page thresholds, because those need 6 or 14.4,
and yet it spends the whole budget within the period. The ticket puts it in a
queue where someone reads it on a working day. Do not page on it. A page
that is not urgent trains people to ignore pages.

In the lab the ticket alert fires beside the page. That is an artefact of the
cluster holding minutes of history, not how the rules behave on a long-lived
service. The "How it works" section works through it.

## The error-budget policy

A budget with no policy is a number. The SRE Workbook says the policy should
cover "the specific actions that must be taken when a service has consumed its
entire error budget", with "a clear escalation path to follow if there is
disagreement on the calculation" ([Implementing SLOs][wb-impl]). It is a
document people agree to before the budget is spent, so that nobody argues
the rules in the middle of an incident.

### The policy as a document

A policy fits on a page. This template is the chapter's, filled in for the
catalog. Put a real one in the repository next to the rules, so a change to it
is a reviewed change.

```text
Error budget policy: bookstore catalog
Owner:        <a named role or person, not "the team">
Reviewed:     <date of the last review>
Next review:  <date, at most one quarter ahead>

SLO:          availability 99.9% over 30 days (budget 0.1%)

Within budget (under 50% spent)
  Releases proceed under the normal release process.

50% of the budget spent
  A ticket is opened. Before the next risky change, the owner reviews what
  has spent the budget and says whether the change goes ahead.

100% of the budget spent
  Risky changes stop. Only a P0 fix or a security fix ships, until the
  service is back within its SLO.

One class of failure over 20% of the budget in a quarter
  A reliability item is added to the next quarter's plan.

Disputed calculation
  Escalate to <a named decision maker>. Record the decision here.

Exceptions
  <who may grant one, how it is recorded, when it expires>
```

Some of this is the Workbook's and some is the guide's choice. From the
Workbook's example policy ([Error budget policy][wb-policy]): when the
service exceeds its budget over the preceding four-week window, "we will halt
all changes and releases other than P0 issues or security fixes until the
service is back within its SLO"; when a single class of outage consumes more
than 20 percent of the budget over a quarter, the team adds a P0 item to the
next quarter's plan; and an unresolved dispute over the calculation is
escalated to the CTO. The Workbook uses a four-week window, and the lab uses
30 days. The 50 percent step, the ticket it opens, and the choice to write
the owner and review date into the document are this chapter's. The
Workbook example has no 50 percent trigger.

### The policy as rules

A document is read once. A rule is evaluated every interval. Step 9 turns the
two budget triggers into Prometheus rules, so the state of the policy is
visible on a dashboard and in the alert list.

```yaml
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
```

The recording rule is the 30-day error ratio divided by the budget fraction
0.001, so 1 means the budget is exactly spent. The two alerts read it at 0.5
and 1. Each carries a `policy` label that names the action, so whoever
receives the alert knows which line of the document applies. The test file
checks both at two spends of the budget.

```yaml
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
```

At 0.06 percent of requests failed over 30 days, 60 percent of the budget is
gone: the half-spent ticket fires and the page does not. At 0.12 percent,
120 percent is gone, and the page fires.

State the limit plainly. An alert is a signal. The freeze itself is a human
or a pipeline decision. The alert does not stop a deploy, and a team that
ignores the page has no policy, only a rule. The next sections wire one
signal, the burn rate, into a gate that does stop a rollout. For a
dependency you do not own, the freeze may not be yours to call, which is why
the document names who decides.

A 30-day `increase` also needs 30 days of data. Prometheus keeps 15 days by
default when neither retention flag is set ([storage][prom-storage]), so a
production server needs its retention raised before this rule can read a
full window.

## SLOs as code

An SLO kept in a wiki drifts. The target changes in a meeting, the PromQL in
a dashboard gets edited by hand, and nobody can say which version of the
rule an alert came from. This section keeps the SLO in a file that a tool
turns into Prometheus rules. The rules then go through the same review and
the same tests as the rest of the repository.

Sloth is the tool this chapter uses. It reads a spec and writes Prometheus
recording and alerting rules. Its spec formats are its own default spec,
Kubernetes resources and OpenSLO ([Sloth introduction][sloth-intro]). The lab
uses Sloth v0.16.0, which publishes a `checksums.txt` with each release. The
script checks the binary against that file before it runs it
([Sloth v0.16.0 release][sloth-rel]).

### A Sloth spec

The lab spec describes the `bookstore-catalog` service with two SLOs. The
availability objective is 99.9. The latency objective is 99, measured at the
`le="0.25"` bucket of the request duration histogram, which exists because
the catalog uses `prometheus.DefBuckets`.

```yaml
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
```

Read it as the SLO catalogue: a service, an owner, and per SLO a target, an
error query and a total query. The `{{.window}}` placeholder is where Sloth
writes each window in turn, so the same two queries become the 5 minute, 30
minute, 1 hour and longer ratios. The `alerting` block names the alert and
puts a `severity` label on the page and the ticket variants. A reviewer
reads this file. They do not read 34 generated rules.

### What Sloth generated

Step 10 validates the spec, generates the rules and checks them with
promtool. The file holds 34 rules: 30 recording rules and 4 alert rules
(step 11 counts them the way a reader can). Each SLO gets three groups, one
of ratios per window, one of meta series such as the budget and the burn
rate, and one of alerts. The meta group records
`slo:current_burn_rate:ratio`, which is the 5 minute ratio divided by the
budget fraction. The gate later in this section reads that series.

The alert rules carry the windows and burn rates. Step 11 prints them for the
availability SLO: 14.4 over 5 minutes and 1 hour, 6 over 30 minutes and 6
hours, 3 over 2 hours and 1 day, 1 over 6 hours and 3 days. The first two
rows page, and the last two open a ticket. This is the generated page alert,
shown as a fragment. The selectors are trimmed to the `sloth_slo` label and
the annotations are left out:

```yaml
- alert: CatalogAvailability
  expr: |
    (
        max(slo:sli_error:ratio_rate5m{sloth_slo="availability"} > (14.4 * 0.0009999999999999432)) without (sloth_window)
        and
        max(slo:sli_error:ratio_rate1h{sloth_slo="availability"} > (14.4 * 0.0009999999999999432)) without (sloth_window)
    )
    or
    (
        max(slo:sli_error:ratio_rate30m{sloth_slo="availability"} > (6 * 0.0009999999999999432)) without (sloth_window)
        and
        max(slo:sli_error:ratio_rate6h{sloth_slo="availability"} > (6 * 0.0009999999999999432)) without (sloth_window)
    )
  labels:
    severity: page
    sloth_severity: page
    team: platform
```

It is the hand-written page rule from earlier, with two differences. The
budget is `0.0009999999999999432`, not 0.001, because Sloth computes one
minus the target in floating point. The difference is far below anything
that matters and harmless, but it is why a reader who greps for `0.001` will
not find it. And each side is wrapped in `max(...) without (sloth_window)`,
which the "How it works" section explains. The generated file is too long to
print. The lab keeps it as `sloth.rules.yaml` and cites it by name.

The page and the ticket share one alert name, `CatalogAvailability`, and
differ by label. So a test matches an alert by name and labels, and the
severity decides which one it is. Step 12 runs the same three scenarios
against the generated rules that step 6 ran against the hand-written ones. The
test file is the earlier one with the alert name, the labels and the series
names changed, and it passes. Keep the test file next to the spec. A change
to the spec then fails in CI when the rules stop matching the scenarios.

### OpenSLO, and what Sloth reads of it

[OpenSLO][openslo] is a vendor-neutral YAML spec for SLOs. It defines three
schema versions, `v1`, `v2alpha` and `v1alpha`. The newer two include kinds
for alert policies, alert conditions and notification targets. The old one,
`v1alpha`, has only `SLO` and `Service`. Sloth reads only `openslo/v1alpha`,
and only a narrow case of it: ratio objectives, a Prometheus data source with
PromQL, a 30 day window, and no alerting ([Sloth OpenSLO][sloth-openslo]).

This is the lab's file. It describes the availability SLO of the spec above.
It is an OpenSLO document, not a Kubernetes manifest, so nothing applies it
to a cluster. The fence is labelled `markdown` on purpose: the block is an
OpenSLO document with `{{.window}}` placeholders, not a Kubernetes manifest.

```markdown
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
```

Step 13 validates it with `oslo`, the OpenSLO validator, at v0.13.0
([oslo release][oslo-rel]), and hands it to Sloth. Sloth turns it into 15
recording rules and 0 alert rules. The alerting is not in the file and not in
what Sloth reads of it, so the alerts still come from Sloth's own spec or
from hand-written rules. A portable file moves the objective between tools.
It does not move the page.

Sloth's own OpenSLO example does not pass `oslo validate` 0.13.0. The
validator rejects it because the objective has no `value`, and because a
`timeWindow` without `isRolling` needs a calendar. The lab's file adds
`value: 1` and `isRolling: true`, and then passes both `oslo` and Sloth (the
example is [`openslo-getting-started.yml`][sloth-example] at v0.16.0). So a
portable file still needs checking by two tools: the validator for the
schema, and the consumer for what it can use.

### Pyrra, and when to pick it

One default tool per job: here Sloth is the default for turning objectives
into rules, because it generates plain rule files that a CI job can unit-test
with `promtool`. [Pyrra][pyrra] is the other common choice. It is Apache-2.0
and lives in the `prometheus-community` organisation. It declares an SLO as a
`ServiceLevelObjective` object with a target, a window and an indicator, it
generates recording rules and four multi burn rate alerts with different
severities, and it ships a UI that shows the objectives, budgets and burn
rates.

Pick Pyrra when the team wants its objectives as objects in the cluster and
a UI to read them. Pick Sloth when the rule file in Git, tested before it
reaches a server, matters more. This chapter did not run Pyrra. Sloth also
has a Kubernetes spec, a custom resource that runs in CLI mode or in
controller mode and generates Prometheus Operator rule resources
([Sloth Kubernetes spec][sloth-k8s]). The lab did not run that either. Both
are listed under "Cited, not run".

## Tying the budget to a rollout gate

An error budget tells a team how much failure it has left. A rollout gate
turns that number into a decision. The gate asks whether the service is
burning its budget faster than it can afford right now, and it stops the
rollout if it is. It enforces the policy of the previous section. It does
not write it.

The gate reads the burn rate that Sloth records. It is an Argo Rollouts
`AnalysisRun` that uses the Prometheus provider. Argo defines an
`AnalysisTemplate` as the spec of how to analyse and an `AnalysisRun` as an
instance of it ([Argo Rollouts analysis][argo-analysis]). The lab uses a bare
`AnalysisRun`, which is the simplest form. This is the manifest, complete:

```yaml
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
```

Read the fields in order. `interval: 10s` and `count: 3` take three
measurements ten seconds apart. `failureLimit: 0` allows no failed
measurement, so a single bad reading fails the run, and the run passes only
when all three are good ([Argo Rollouts analysis][argo-analysis]). The
Prometheus provider returns a vector, so `result` is a list and `result[0]`
is the first sample ([Prometheus provider][argo-prom]). The query selects the
availability SLO by its `sloth_id`, so exactly one series comes back.

The condition has two clauses. `len(result) > 0` fails the run when the query
returns nothing. An empty result is a missing series, a renamed metric or an
unreachable Prometheus, and none of those should pass a release.
`result[0] < 1` passes only while the burn rate is under 1, which means the
budget is lasting the whole period. A threshold of 1 is a choice. It is far
stricter than the page at 14.4, so the gate holds a release while the service
burns faster than it can afford, even if nobody has been paged.

The lab ran the gate three ways. While the service was healthy it passed,
with measurements of 0. While 5 percent of requests failed it failed, with a
measurement of 15.1. On a series that does not exist it failed, with an empty
result. The last is a deliberate step. The lab ran a standalone
`AnalysisRun`, not a `Rollout` with a canary step, so it shows the analysis
and not a rollout being held. The no-data case is made from the same file
with `sed`, by pointing the query at an SLO id that does not exist.

This is not the gate in [15.06][c1506]. That template judges the canary's own
pods over two minutes: a success ratio against 0.999, a p99 latency and CPU,
each with the same `len(result) > 0` guard. The burn-rate gate judges the
service's budget, not the canary's pods. They combine: the canary analysis
says whether this release is bad, and the burn-rate gate says whether the
service can afford any release now. This chapter does not restate 15.06.

One caution about the reading. The gate reads the 5 minute window, and that
window clears first when the errors stop, as step 21 shows. A gate on it
reopens the release once that window holds no errors, while the 1 hour window
still shows a burn. If the policy needs to hold longer, gate on a longer
window or on the budget-spent series from the policy rules.

## Alert review

The lab's page alert was firing 57 seconds after the errors began, and the
ticket alert was firing beside it. 228 seconds after the errors stopped the
5 minute ratio was back under 14.4 x 0.001, while the 1 hour ratio, and the
30 minute and 6 hour ratios against 6 x 0.001, were all still above. Both
alerts were still firing. The ticket fires beside the page here only because
the cluster holds minutes of history, so the long windows are made of the
same few minutes. On a service with a long healthy history, the 6 hour and 3 day
windows are mostly healthy hours, which dilute a short burn. Do not read the
lab's timing as how a long-lived service behaves.

Review each alert on three points:

- The windows and the burn rate match the policy the alert is meant to
  enforce.
- Page only on a symptom users feel. Send the slow burns to a ticket.
- The alert has an owner who will act on it, and the action is written down.

Once a quarter, list every page: which rule produced it, whether anyone could
act on it, and whether it should have been a ticket. A rule that paged and
needed no action is a candidate to loosen or to demote. A rule that never
fires needs a test that proves it still can.

The lab reads alerts from the Prometheus API and runs no Alertmanager. In a
real cluster Alertmanager takes care of "deduplicating, grouping, and
routing" alerts to receivers, and also of silencing and inhibition
([Alertmanager][alertmanager]). Check the routing as well as the rule. A
correct rule that pages the wrong team does not protect the budget.

## Hands-on: the budget on a lab bench

**Run it with its script.** The blocks below show what
[labs/06-07.sh](../examples/security-lab/labs/06-07.sh) runs, so do not paste
them as they stand.

This lab turns the arithmetic above into commands you can run and check.
Parts 1 to 3 need no cluster. Part 4 runs the burn-rate gate on a kind
cluster, after Part 3. Run it only against a cluster you own.

### Lab header

- **Platforms and tools.** The script supports linux-amd64, linux-arm64 and
  darwin-arm64 and exits 2 on anything else, such as an Intel Mac. Part 4 also
  needs kubectl, Helm, `jq` and `curl`.
- **Tier A.** Parts 1 to 3 need no cluster and start no Pod. Part 4 needs a
  kind cluster, and the script refuses to start it unless the kubectl context
  begins with `kind-`. The script is
  [`labs/06-07.sh`](../examples/security-lab/labs/06-07.sh). Run it from
  `full-guide/` with `bash examples/security-lab/labs/06-07.sh`. The recorded
  output is [`evidence/06-07.txt`](../examples/security-lab/evidence/06-07.txt).
- **Tools for Parts 1 to 3.** promtool 3.16.0 from the
  [Prometheus v3.16.0 release][promtool-rel], Sloth v0.16.0 from the
  [Sloth v0.16.0 release][sloth-rel] and oslo 0.13.0 from the
  [oslo v0.13.0 release][oslo-rel]. Each is downloaded at the pinned release
  and checked against the SHA-256 the release publishes: Prometheus's
  [`sha256sums.txt`][prom-sums], Sloth's [`checksums.txt`][sloth-sums] and
  oslo's `oslo-0.13.0.sha256`. The script also requires the published file to
  list the pinned hash, so a replaced checksum file does not pass.
- **Cluster for Part 4.** kind v0.33.0 with one node on Kubernetes v1.37.0,
  kubectl v1.37.2 and Helm v3.22.1, on a GitHub Actions runner with 4 vCPU
  and about 16 GiB of memory. The workflow input is `cluster=kind`.
- **The run.** The output below is from [run 48681318701][run], attempt 1.
  It was the third run of the lab, and the whole lab step took 15 min 25 s.
- **A kind node is a container.** It runs on the machine that runs kind and
  shares that machine's kernel. The traffic in Part 4 is synthetic, so the
  lab shows the rule pipeline and not a real service. Nothing reaches a
  cloud account.
- **Cleanup.** Described after Part 4. The script deletes what it creates,
  including five CustomResourceDefinitions.

**What did not work the first time.**

- A formatting trap in the budget table. Printing the 99.9 percent budget with
  `%d` gives 51839 failed requests, because the product is 51839.99999999704
  and `%d` truncates. The script rounds with `%.0f`, which prints 51840.
- Sloth's own OpenSLO example does not pass `oslo validate` 0.13.0. The lab's
  file adds the two missing fields, as the OpenSLO section above says.
- The first runner run failed the healthy gate. The burn-rate series had not
  been evaluated yet, so the query returned `[]` and the gate failed closed,
  as it should. The script now waits for the series, and keeps a no-data
  failure as a deliberate step, 18b.
- The second run waited for the page alert to clear and timed out after 607
  seconds. The page rule's second row, 6 x over 30 minutes and 6 hours, stays
  true for as long as the lab holds only minutes of history. The script now
  shows the 5 minute window clearing while the longer windows stay above their
  thresholds, instead of waiting for the page.
- For the same reason the page and the ticket alerts fire together in the
  lab.

### Part 1: download the tools and read the arithmetic

**Step 1, download and verify.** The script downloads the three tools and
checks each against the published SHA-256. It prints one line per file. The
file names carry the platform of the machine that ran it, `linux-amd64` here.

<!-- gate: output -->
```text
prometheus-3.16.0.linux-amd64.tar.gz: sha256 matches the release's published checksum
sloth-linux-amd64: sha256 matches the release's published checksum
oslo-0.13.0-linux-amd64: sha256 matches the release's published checksum
```

Do not skip the check. A binary you run without it is a binary you trusted
without evidence.

**Step 2, the tool versions.** Confirm that the binaries on your path are the
pinned ones before you go on.

```bash
promtool --version | head -1 | cut -d' ' -f1-3
```

<!-- gate: output -->
```text
promtool, version 3.16.0
```

```bash
sloth version; echo
```

<!-- gate: output -->
```text
v0.16.0
```

```bash
oslo --version
```

<!-- gate: output -->
```text
oslo version 0.13.0
```

**Step 3, what each availability target allows in 30 days.** The awk program
works in minutes for a 30-day period, 43,200 minutes, and in requests for the
lab's 51,840,000 requests in the same period. It rounds the request count with
`%.0f`.

```bash
awk 'BEGIN {
  printf "%-8s %-22s %s\n", "SLO", "bad minutes in 30 days", "failed requests of 51840000"
  n = split("99 99.5 99.9 99.95 99.99", t, " ")
  for (i = 1; i <= n; i++) {
    b = (100 - t[i]) / 100
    printf "%-8s %-22.2f %.0f\n", t[i] "%", b * 43200, b * 51840000
  }
}'
```

<!-- gate: output -->
```text
SLO      bad minutes in 30 days failed requests of 51840000
99%      432.00                 518400
99.5%    216.00                 259200
99.9%    43.20                  51840
99.95%   21.60                  25920
99.99%   4.32                   5184
```

Read the 99.9% row: 43.20 bad minutes, or 51,840 failed requests. Going to
99.99% cuts the allowance to 4.32 minutes.

**Step 4, burn rate, window and the share of a 30-day budget.** The program
uses one 720-hour period for every row, so a window's share is its burn rate
times its length, divided by 720. The last column is the hours it takes to
spend the whole budget at that burn rate.

```bash
awk 'BEGIN {
  printf "%-10s %-8s %-18s %s\n", "burn rate", "window", "budget spent", "hours to spend it all"
  split("14.4 6 3 1", b, " "); split("1 6 24 72", w, " ")
  for (i = 1; i <= 4; i++)
    printf "%-10s %-8s %-18s %.0f\n", b[i], w[i] "h", sprintf("%.0f%%", b[i] * w[i] / 720 * 100), 720 / b[i]
  printf "\npage threshold on the error ratio, 99.9%% SLO: 14.4 x 0.001 = %.4f\n", 14.4 * 0.001
  printf "page threshold on the error ratio, 6 x 0.001 = %.3f\n", 6 * 0.001
}'
```

<!-- gate: output -->
```text
burn rate  window   budget spent       hours to spend it all
14.4       1h       2%                 50
6          6h       5%                 120
3          24h      10%                240
1          72h      10%                720

page threshold on the error ratio, 99.9% SLO: 14.4 x 0.001 = 0.0144
page threshold on the error ratio, 6 x 0.001 = 0.006
```

A burn rate of 14.4 over one hour spends 2 percent of the budget, and at
that pace the whole budget is gone in 50 hours. The page threshold is the
error ratio that burns at that rate: 14.4 times the 0.001 a 99.9 percent SLO
allows, which is 0.0144.

### Part 2: the rules by hand, proved with promtool

The script writes `hand.rules.yaml`, `hand.test.yaml`, `window.test.yaml`,
`policy.rules.yaml` and `policy.test.yaml`. They are the files printed in the
sections above. Copy them out of the chapter or let the script write them.

**Step 5, promtool checks the rule file.** It confirms that every rule parses
and has the fields Prometheus needs. It does not test what the rules compute.
Step 6 does that.

```bash
promtool check rules hand.rules.yaml
```

<!-- gate: output -->
```text
Checking hand.rules.yaml
  SUCCESS: 7 rules found
```

The seven rules are five recording rules and two alerts.

**Step 6, promtool unit tests on three scenarios.** The test file feeds the
synthetic series of the three scenarios into the rules and checks which
alerts are firing at which times. The script prints the scenario names above
the command. Here they are as comments:

```bash
# fast burn: 5 percent errors for an hour after 3 clean days. The page alert fires at minute 58.
# 30 minutes after recovery the 1h ratio is still above 14.4 x 0.001, the 5m ratio is not, and the alert is gone.
# slow burn: 0.2 percent errors for 3 days. No page, one ticket.
promtool test rules hand.test.yaml
```

<!-- gate: output -->
```text
Processing test file: hand.test.yaml
  SUCCESS
```

**Step 7, a deliberate failure.** The next command runs the same test with a
wrong expectation: the page alert should still be firing 30 minutes after
recovery. promtool must fail it. The first `sed` builds the wrong file from
`hand.test.yaml`. The second `sed` keeps the first three lines of the output,
and `PIPESTATUS` keeps promtool's exit code instead of the exit code of `sed`.

```bash
sed 's/exp_alerts: \[\]/exp_alerts: [{exp_labels: {severity: page, service: catalog}}]/' hand.test.yaml > hand-wrong.test.yaml
promtool test rules hand-wrong.test.yaml 2>&1 | sed -n '1,3p'; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
Processing test file: hand-wrong.test.yaml
  FAILED:
    name: fast burn at 5 percent errors, then recovery,
exit=1
```

The failure is the point of the step. A test that cannot fail proves nothing,
and exit 1 is what a CI job stops on.

**Step 8, a request-based SLI and a window-based SLI on the same day.** The
test file is the one printed in "Request-based or window-based". It asserts
the three numbers quoted there: 0.0004, 0.96 and 0.57.

```bash
promtool test rules window.test.yaml
```

<!-- gate: output -->
```text
Processing test file: window.test.yaml
  SUCCESS
```

**Step 9, the error-budget policy trigger.** The rules and their test are the
ones printed under "The policy as rules".

```bash
promtool check rules policy.rules.yaml
```

<!-- gate: output -->
```text
Checking policy.rules.yaml
  SUCCESS: 3 rules found
```

```bash
promtool test rules policy.test.yaml
```

<!-- gate: output -->
```text
Processing test file: policy.test.yaml
  SUCCESS
```

The rule only shows when the policy applies. It cannot decide what the policy
should say, and that is a decision a team writes down ahead of time.

### Part 3: the same objectives as code

Part 3 writes the same objectives as a spec and lets Sloth generate the
rules. The script writes the spec `slo.yaml` and the OpenSLO file
`openslo.yaml`, the two files printed above. The generated `sloth.rules.yaml`
is too long to print, so the steps cite it by name. The test file
`sloth.test.yaml` that step 12 runs is not printed either. The script builds it
from the hand-written test with `awk` and `sed` edits, so run the script
instead of retyping it.

**Step 10, validate the spec and generate the rules.** The script adds an
`echo` after each Sloth command so that its exit code shows.

```bash
sloth validate -i slo.yaml --no-log; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```bash
sloth generate -i slo.yaml -o sloth.rules.yaml --no-log; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```bash
promtool check rules sloth.rules.yaml
```

<!-- gate: output -->
```text
Checking sloth.rules.yaml
  SUCCESS: 34 rules found
```

**Step 11, the windows and thresholds Sloth generated.** Two `grep` counts
check the totals. The awk program then prints each window and its burn rate
for the availability alert. It stops at the latency SLO, so its output covers
only the availability alerts.

```bash
grep -cE '^  - record: ' sloth.rules.yaml
```

<!-- gate: output -->
```text
30
```

```bash
grep -cE '^  - alert: ' sloth.rules.yaml
```

<!-- gate: output -->
```text
4
```

The 34 rules are 30 recording rules and 4 alert rules.

```bash
awk '/alert: CatalogAvailability/ {a=1} /name: sloth-slo-sli-recordings-bookstore-catalog-latency/ {exit} a && /ratio_rate/ {w=$0; sub(/.*ratio_rate/, "", w); sub(/\{.*/, "", w); t=$0; sub(/.*> \(/, "", t); sub(/ \*.*/, "", t); print "window " w ", burn rate " t}' sloth.rules.yaml
```

<!-- gate: output -->
```text
window 5m, burn rate 14.4
window 1h, burn rate 14.4
window 30m, burn rate 6
window 6h, burn rate 6
window 2h, burn rate 3
window 1d, burn rate 3
window 6h, burn rate 1
window 3d, burn rate 1
```

Each pair is a short window and then its long window. The first, second and
fourth rows match the [SRE Workbook table][wb-alert]. The third, 3 over 2
hours and 1 day, is Sloth's extra ticket row.

**Step 12, the same scenarios against the generated rules.** They are the
scenarios step 6 ran, with the Sloth alert name and labels.

```bash
promtool test rules sloth.test.yaml
```

<!-- gate: output -->
```text
Processing test file: sloth.test.yaml
  SUCCESS
```

**Step 13, OpenSLO, the portable spec.** The script validates the lab's file
with oslo, then generates rules from it with Sloth, then counts them.

```bash
oslo validate -f openslo.yaml
```

<!-- gate: output -->
```text
Valid!
```

```bash
sloth generate -i openslo.yaml -o openslo.rules.yaml --no-log
```

This command prints nothing. Its output is the rule file, which promtool
checks next.

```bash
promtool check rules openslo.rules.yaml
```

<!-- gate: output -->
```text
Checking openslo.rules.yaml
  SUCCESS: 15 rules found
```

```bash
grep -cE '^  - record: ' openslo.rules.yaml
```

<!-- gate: output -->
```text
15
```

```bash
grep -cE '^  - alert: ' openslo.rules.yaml
```

<!-- gate: output -->
```text
0
```

The OpenSLO file gives 15 recording rules and no alert rules. The 30
recording rules and 4 alert rules in step 11 came from Sloth's own spec,
which carries the `alerting` block. The tool that reads a portable spec may
do less with it than the tool that wrote the spec. Check what a tool produces
before you rely on it for alerts.

### Part 4: the burn-rate pipeline on a kind cluster

Part 4 runs the pipeline on a kind cluster you own, built as
[00.07](../00-foundations/07-local-cluster-setup.md) builds one. Two
namespaces, `p06-07-slo` and `p06-07-argo`, carry the `restricted` Pod
Security level, and each runs under a default-deny NetworkPolicy. Every flow
the pipeline needs is an explicit allow with a name.

The workload is synthetic. A small Python exporter stands in for the catalog:
it serves the catalog's metric names at 20 requests a second and fails a share
of them when the lab asks it to. Prometheus scrapes it, loads the Sloth rules
and answers the burn-rate queries. The Argo Rollouts controller runs an
`AnalysisRun` that asks Prometheus for a value and passes or fails on it. No
real traffic reaches the cluster, so the numbers show how the pipeline
reacts. They do not show how a real service behaves.

The images and the chart are pinned by digest from their first appearance,
with the tag in a comment. The digests were resolved on 2026-12-11.

- **Exporter.** `python:3.13-slim`, index digest `sha256:168d3a5d...e82a7`,
  from `docker buildx imagetools inspect`.
- **Prometheus.** `v3.16.0`, index digest `sha256:93320545...773cd`, from
  `docker buildx imagetools inspect`.
- **Argo Rollouts chart.** `2.43.8`, OCI digest `sha256:09afe233...ab1ed`,
  which `helm pull` printed.
- **Argo Rollouts controller.** `v1.10.1`, digest `sha256:fbcc4cf0...69396`,
  from `docker buildx imagetools inspect`. The image declares user 999.

The manifests below carry the full digests. Sloth `v0.16.0` generated the
rules that Prometheus loads. The lab keeps the Argo Rollouts chart and
controller that the guide already uses. The newest release, v1.11.0, is
listed under "Cited, not run".

**The namespaces.** Both are labelled at `restricted` for enforce, audit and
warn, pinned to the Pod Security version for Kubernetes v1.37.

```yaml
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
```

**The exporter.** `exporter.py` is a short Python program, written only by
the lab script and not printed, that keeps counters for `http_requests_total{handler="books"}` with
`code` 200 and 500, a duration histogram with `le` bounds 0.1, 0.25, 0.5 and
`+Inf`, and the freshness gauge. A thread adds 20 requests a second to the
counters. It serves `/metrics` on port 8080. A second port, 8081, is bound to
`127.0.0.1`, so only a process inside the pod can reach it. A request to
that port sets the share of requests that fail, and that is how the lab starts
and stops the errors with no extra Service or exposed port.

**Prometheus's config.** It scrapes the exporter every 5 seconds and
evaluates rules every 15 seconds.

```yaml
global:
  scrape_interval: 5s
  evaluation_interval: 15s
rule_files:
  - /etc/rules/sloth.rules.yaml
scrape_configs:
  - job_name: catalog
    static_configs:
      - targets: ["exporter.p06-07-slo.svc.cluster.local:8080"]
```

**The stack.** Two ServiceAccounts, two Deployments, two Services and four
NetworkPolicies, in one file. Every pod carries the baseline from
[Part 01 ch.01](../01-core-workloads/01-pods.md), which that chapter
explains field by field: no token mounted, a numeric non-root user, the
default seccomp profile, no privilege escalation, a read-only root file
system, all capabilities dropped, requests and a memory limit, and `/tmp` as
an `emptyDir`.

Four choices are particular to this lab. The `python:3.13-slim` image runs as
root by default, so the manifest sets user and group 65532 and
`runAsNonRoot: true`, and the program is mounted read-only from a
ConfigMap. `PYTHONDONTWRITEBYTECODE=1` stops Python trying to write
`.pyc` files onto the read-only root. Prometheus runs as 65534 and writes its
data to an `emptyDir`, with a 2 hour retention so the lab's data stays small.
And the NetworkPolicies start from a default-deny for the namespace, then
allow Prometheus to reach the exporter on 8080, the exporter to accept only
that, Prometheus to resolve names through `kube-dns`, and the controller
namespace to reach Prometheus on 9090. The exporter has no egress rule at
all, so it can send nothing.

```yaml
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
```

**The Argo Rollouts values and the controller's network policy.** The chart
is installed from its OCI digest into its own namespace. The values pin the
controller image by digest, run it as user 999, the user the image declares,
and set requests and a memory limit.

```yaml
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
```

`installCRDs: true` installs the five Argo Rollouts CustomResourceDefinitions,
which are cluster-scoped. The cleanup removes them. The controller then gets
a default-deny and one egress policy.

```yaml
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
```

The first two egress rules are narrow: DNS, and Prometheus on 9090. The third
is the widest rule in the lab. The controller must reach the API server, a
NetworkPolicy cannot name the API server by selector, and so the rule allows
any destination on ports 6443 and 443. On a cluster where you know the API
server's address, replace the `ipBlock` with it.

**Start clean.** Step 14 deletes any namespace left from an earlier run and
waits until both are gone.

<!-- gate: output -->
```text
none left
```

**Step 15, admit the namespaces and the stack at `restricted`.** The script
applies the namespaces without printing, then shows the label on each.

```bash
kubectl apply -f ns.yaml
```

```bash
kubectl get ns p06-07-slo p06-07-argo -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
NAME          STATUS   AGE   ENFORCE
p06-07-slo    Active   0s    restricted
p06-07-argo   Active   0s    restricted
```

The exporter's code, Prometheus's config and the Sloth rules go in as
ConfigMaps, and the stack follows.

```bash
kubectl -n p06-07-slo create configmap exporter-code --from-file=exporter.py
```

<!-- gate: output -->
```text
configmap/exporter-code created
```

```bash
kubectl -n p06-07-slo create configmap prometheus-config --from-file=prometheus.yml
```

<!-- gate: output -->
```text
configmap/prometheus-config created
```

```bash
kubectl -n p06-07-slo create configmap sloth-rules --from-file=sloth.rules.yaml
```

<!-- gate: output -->
```text
configmap/sloth-rules created
```

```bash
kubectl apply -f stack.yaml
```

<!-- gate: output -->
```text
serviceaccount/exporter created
serviceaccount/prometheus created
deployment.apps/exporter created
service/exporter created
deployment.apps/prometheus created
service/prometheus created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/exporter-from-prometheus created
networkpolicy.networking.k8s.io/prometheus-to-exporter-and-dns created
networkpolicy.networking.k8s.io/prometheus-from-argo created
```

Both Deployments are admitted under `enforce: restricted`, and they roll out.

```bash
kubectl -n p06-07-slo rollout status deploy/exporter --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "exporter" rollout to finish: 0 of 1 updated replicas are available...
deployment "exporter" successfully rolled out
```

```bash
kubectl -n p06-07-slo rollout status deploy/prometheus --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "prometheus" rollout to finish: 0 of 1 updated replicas are available...
deployment "prometheus" successfully rolled out
```

The script then opens a port-forward to Prometheus on `127.0.0.1:19090`, and
defines `ctl`, a helper that sets the exporter's failure share through the
loopback-only control port.

```bash
kubectl -n p06-07-slo port-forward svc/prometheus 19090:9090 &
ctl() { kubectl -n p06-07-slo exec deploy/exporter -- python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:8081/set?$1').read().decode().strip())"; }
```

**Step 16, install the Argo Rollouts controller from a chart pinned by
digest.** The `grep` keeps the two lines that matter out of the install's long
notes.

```bash
helm install p06-07-rollouts oci://ghcr.io/argoproj/argo-helm/argo-rollouts@sha256:09afe23380ec7f804221fb31471e0225cd6328586df2cff4da6093da62aab1ed -n p06-07-argo -f argo-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS):'
```

<!-- gate: output -->
```text
NAME: p06-07-rollouts
STATUS: deployed
```

```bash
kubectl -n p06-07-argo get deploy p06-07-rollouts
```

<!-- gate: output -->
```text
NAME              READY   UP-TO-DATE   AVAILABLE   AGE
p06-07-rollouts   1/1     1            1           6s
```

The controller became available in a namespace that enforces `restricted`, so
the chart's pod and the values above pass admission at that level.

**Step 17, read both SLOs while the service is healthy.** The script waits for
the first recorded error ratio and for both burn rates, then lets the healthy
baseline run for three minutes before it reads them. The first two lines are
printed by the script, not by a command.

<!-- gate: output -->
```text
first ratio recorded after about 12 second(s)
both burn rates recorded after about 20 second(s)
```

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=slo:current_burn_rate:ratio' | jq -r '.data.result[] | [.metric.sloth_slo, .value[1]] | @tsv' | sort
```

<!-- gate: output -->
```text
availability    0
latency 0
```

```bash
curl -s http://127.0.0.1:19090/api/v1/alerts | jq '.data.alerts | length'
```

<!-- gate: output -->
```text
0
```

Both burn rates are 0 and no alert is firing.

**Step 18, default-deny in the controller namespace, then the gate against a
healthy service.** The gate is the `AnalysisRun` printed in "Tying the budget
to a rollout gate", saved as `gate.yaml`. It lives in `p06-07-slo` and the
controller in `p06-07-argo` runs it, so its query crosses the namespace
boundary through the two allow rules.

```bash
kubectl apply -f argo-netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/controller-egress created
```

```bash
kubectl apply -f gate.yaml
```

<!-- gate: output -->
```text
analysisrun.argoproj.io/gate-healthy created
```

```bash
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Successful analysisrun/gate-healthy --timeout=180s
```

<!-- gate: output -->
```text
analysisrun.argoproj.io/gate-healthy condition met
```

```bash
kubectl -n p06-07-slo get analysisrun gate-healthy -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
```

<!-- gate: output -->
```text
Successful
Successful [0]
Successful [0]
Successful [0]
```

All three measurements read 0 and passed. The query reached Prometheus under
default-deny, which shows the allowed path works. It does not show a denied
one.

**Step 18b is a deliberate failure: the gate on a series that does not
exist.** The script makes the second gate from the first with `sed`. It
renames the run and points the query at an SLO id that does not exist.

```bash
sed -e 's/gate-healthy/gate-nodata/' -e 's/bookstore-catalog-availability/no-such-slo/' gate.yaml > gate-nodata.yaml
```

```bash
kubectl apply -f gate-nodata.yaml
```

<!-- gate: output -->
```text
analysisrun.argoproj.io/gate-nodata created
```

```bash
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Failed analysisrun/gate-nodata --timeout=180s
```

<!-- gate: output -->
```text
analysisrun.argoproj.io/gate-nodata condition met
```

```bash
kubectl -n p06-07-slo get analysisrun gate-nodata -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
```

<!-- gate: output -->
```text
Failed
Failed []
```

The run is `Failed` and its measurement is the empty list. Nothing in the
query matched, `len(result) > 0` was false, and the gate failed closed. This
is the control the chapter teaches, shown working. A gate that passed on
missing data would let a release through while the dashboard that should have
stopped it was blank.

**Step 19 is a deliberate action: burn the budget.** The `ctl` helper makes
the exporter fail 5 percent of its requests. The SLO allows 0.1 percent, so 5
percent is a burn rate of 50. The script polls the alerts once a second and
reports the time the page alert is firing. Once the page is firing, it then
times how long the 5 minute burn rate takes to cross 14.4.

```bash
ctl 'error_ratio=0.05'
```

<!-- gate: output -->
```text
error_ratio=0.05 slow_ratio=0.0

the page alert was firing after about 57 second(s) (57 polls)
the 5-minute burn rate was above 14.4 after about 38 second(s)
```

The page alert was firing 57 seconds after the errors began. The 5 minute
burn rate was above 14.4 about 38 seconds after that, roughly 95 seconds in,
because the script starts the second timer only when the first poll ends. The
two numbers are not measured from the same start. The page therefore fired
through the second row, 6 times the budget rate over 30 minutes and 6 hours,
because the lab's 30 minute and 6 hour windows hold only minutes of data. The
first row, 14.4 over 1 hour and 5 minutes, was still false when the page
fired. The ticket alert, which reads the longer windows, is firing beside it.

```bash
curl -s http://127.0.0.1:19090/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.severity, .state] | @tsv'
```

<!-- gate: output -->
```text
CatalogAvailability page    firing
CatalogAvailability ticket  firing
```

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=slo:current_burn_rate:ratio{sloth_slo="availability"} > bool 14.4' | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
1
```

The `> bool 14.4` form returns 1 while the burn rate is above 14.4.

**Step 20, the same gate while the budget burns.** `gate-burning` is
`gate.yaml` with the name changed by `sed`. The failure here is the gate
working as designed, not a deliberate fault like step 18b.

```bash
sed 's/gate-healthy/gate-burning/' gate.yaml > gate-burning.yaml
kubectl apply -f gate-burning.yaml
```

```bash
kubectl -n p06-07-slo wait --for=jsonpath='{.status.phase}'=Failed analysisrun/gate-burning --timeout=180s
```

<!-- gate: output -->
```text
analysisrun.argoproj.io/gate-burning condition met
```

```bash
kubectl -n p06-07-slo get analysisrun gate-burning -o jsonpath='{.status.phase}{"\n"}{range .status.metricResults[0].measurements[*]}{.phase}{" "}{.value}{"\n"}{end}'
```

<!-- gate: output -->
```text
Failed
Failed [15.115035167648465]
```

The run failed on its first measurement, 15.1. That is above 1, so the gate
holds the release, and below the 50 that a window made only of errors would
read, because the 5 minute window still held healthy samples when the gate
ran. It is a reading of the numbers, not a captured fact.

**Step 21, the errors stop.** The script lets the errors run for five and a
half minutes in all, then sets the failure share back to 0 and times how long
the 5 minute ratio takes to fall back under the page threshold.

```bash
ctl 'error_ratio=0'
```

<!-- gate: output -->
```text
error_ratio=0.0 slow_ratio=0.0

the 5-minute error ratio was back under 14.4 x 0.001 after about 228 second(s)
```

Then it counts, for each window of the page rule, whether the series is above
that row's threshold. Each query returns the number of series above the
threshold, and `or vector(0)` keeps the answer at 0 when nothing matches. The
5 minute window against 14.4 x 0.001:

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate5m{sloth_slo="availability"} > (14.4 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
0
```

The 1 hour window against 14.4 x 0.001:

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate1h{sloth_slo="availability"} > (14.4 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
1
```

The 30 minute window against 6 x 0.001:

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate30m{sloth_slo="availability"} > (6 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
1
```

The 6 hour window against 6 x 0.001:

```bash
curl -s -G http://127.0.0.1:19090/api/v1/query --data-urlencode 'query=count(slo:sli_error:ratio_rate6h{sloth_slo="availability"} > (6 * 0.001)) or vector(0)' | jq -r '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
1
```

And the alerts:

```bash
curl -s http://127.0.0.1:19090/api/v1/alerts | jq -r '.data.alerts[] | [.labels.alertname, .labels.severity, .state] | @tsv'
```

<!-- gate: output -->
```text
CatalogAvailability page    firing
CatalogAvailability ticket  firing
```

228 seconds after the errors stopped, the 5 minute ratio was back under the
threshold, which is the short window doing its job. The 1 hour, 30 minute and
6 hour windows were still above theirs, each counted as 1. Both alerts were
still firing at the last check.

That is what the lab shows, and not what it does not show. It shows the short
window clearing first. It does not show the page clearing, because the script
did not wait for it. The "How it works" section works out why the page was
still firing from these counts, and the page clearing is listed under "Cited,
not run".

**What a reader does with it.** Swap the synthetic exporter for the catalog,
load the generated rules through a `PrometheusRule` as
[Part 06 ch.01](01-observability-metrics.md) does for its alert, and point the
gate's `address` and query at the service's own Prometheus. The rules, the
tests and the gate are unchanged.

### Cleanup

Step 22 removes what the script created and prints one line.

<!-- gate: output -->
```text
namespaces and Argo Rollouts objects deleted
```

The script deletes both namespaces, uninstalls the `p06-07-rollouts` release,
and deletes the five Argo Rollouts CRDs it installed along with the release's
ClusterRole and ClusterRoleBinding. It does this only if it installed the
chart. Before it installs, it checks whether the `analysisruns.argoproj.io`
CRD already exists. If one does, the script skips the Argo part, so it never
removes CRDs it did not install.

The script requests the namespace deletions and does not wait for them. Check
that both namespaces are gone before you reuse their names. The next run's
step 14 waits for you.

## Cited, not run

Each item below was read in its source and was not run in the lab.

- **Pyrra.** A `ServiceLevelObjective` object, a UI, and generated multi burn
  rate alerts. Pyrra v0.10.2 was published on 2026-09-18. Sources:
  [prometheus-community/pyrra](https://github.com/prometheus-community/pyrra)
  and [pyrra.dev](https://pyrra.dev/).
- **Sloth's Kubernetes controller mode and the `PrometheusServiceLevel`
  custom resource.** The spec runs in CLI mode or in controller mode and
  needs its CRD registered on the API server. The lab used the CLI with the
  default spec. Source: [Sloth Kubernetes spec][sloth-k8s].
- **Alertmanager routing of the page and ticket severities.** The lab reads
  alerts from the Prometheus API and runs no Alertmanager. Source:
  [Alertmanager][alertmanager].
- **A real Argo Rollouts canary whose analysis step uses the burn-rate
  gate.** The lab ran a standalone `AnalysisRun` against the Prometheus
  provider, not a `Rollout` that steps traffic. Sources:
  [analysis][argo-analysis] and [Prometheus provider][argo-prom].
- **Argo Rollouts v1.11.0, the newest release.** The lab keeps the chart
  2.43.8 and controller v1.10.1 that the guide already pins. Source:
  [v1.11.0 release][argo-1-11].
- **The freshness SLI on live data, and a full 30 day budget on real
  history.** Freshness is proved in promtool only, and the cluster holds
  minutes of data. Source: [Implementing SLOs][wb-impl].
- **The page alert clearing after recovery.** The lab shows the 5 minute
  window clear while the longer windows stay above their thresholds. It did
  not wait for the page to clear. Source: [Alerting on SLOs][wb-alert].

## How it works under the hood

### Recording rules lag their inputs

A recording rule group evaluates every `evaluation_interval`, 15 seconds in
the lab's Prometheus config. Rules within a group run sequentially with the
same evaluation time ([recording rules][prom-rec]). The page does not say how
groups are ordered against each other, and Sloth puts the ratio rules and the
burn-rate rule in different groups: the ratios in
`sloth-slo-sli-recordings-...` and `slo:current_burn_rate:ratio` in
`sloth-slo-meta-recordings-...`. A rule that reads a series recorded in
another group cannot count on the current cycle's value.

Step 17 shows the effect. The first ratio was recorded after about 12
seconds, and both burn rates, which are computed from the ratio, about 20
seconds after that (the script counts them in turn, so they were recorded
about 32 seconds in). A gate that reads the burn rate in the first seconds of a new rule set
reads a series that does not exist yet. That is what failed run 1: the query
returned `[]` and the gate failed closed, correctly. The script now waits for
the series before it runs the first gate.

### `rate` over a window longer than the data

`rate(x[6h])` uses the samples that fall inside the range. On a series ten
minutes old, a 6 hour `rate` is a ten minute rate. That is why the lab's
1 hour, 6 hour and even 3 day windows were all made of the same few minutes,
and why a long window is a real measure only once the data for it exists.

### Sloth writes the windows for you

Each Sloth recording rule carries a `sloth_window` label with the window it
covers. The two ratio series that a page row compares therefore have
different label sets, and `and` in PromQL matches on all labels, so two
series that differ in `sloth_window` would never match. That is why every
side of the generated expression is wrapped in
`max(...) without (sloth_window)`. The `>` comparison inside the `max`
filters the series, and `without (sloth_window)` drops the label, so that
the two sides of each `and` have the same labels and can be joined.

### Unit tests run the rules on a clock

`promtool test rules` replays synthetic series through the rule files. An
input value such as `0+1000x4320` is promtool's `a+bxn` notation: the series
starts at a, then has n further samples that increase by b ([Unit testing for
rules][prom-unit]). That series has 4,321 samples, one a minute. The test's
`evaluation_interval` defaults to 1 minute. An `alert_rule_test` lists the
alerts expected at an `eval_time`, and an empty `exp_alerts` asserts that
none is firing. A `promql_expr_test` evaluates an expression at an
`eval_time` and compares its samples.

This is why a test of a three-day window does not take three days: the
clock is the test file's. It is also why the test needs the wrong-expectation
twin of step 7. Passing is only evidence if failing is possible.

### Argo reads a vector

The Prometheus provider returns an instant-vector result, so `result` is a
list of samples and `result[0]` is the first ([Prometheus provider][argo-prom]).
A query that returns no series gives an empty list. Step 18 showed the gate
on the healthy service measuring `[0]` and passing, and step 18b showed it on
a missing series measuring `[]` and failing. The guard `len(result) > 0` is
what makes the empty list a failure. [15.06][c1506] says the Argo analysis
documentation marks an empty `[]` as `Failed`, and that it does not document
an unguarded `result[0]` on an empty array, so a template should not rely
on one.

### Why the lab's alerts stayed firing

The page rule has two rows, and the page is true when either is. After the
errors stopped, step 21 counted four windows:

| Page row | Windows (threshold) | Count above | Row is |
|---|---|---|---|
| 1 | 1 h and 5 min (14.4 x 0.001) | 1 and 0 | false |
| 2 | 6 h and 30 min (6 x 0.001) | 1 and 1 | true |

Row 1 is false because its short window cleared, which is the design. Row 2
is true because both of its windows were still above 6 x 0.001. The 30 minute
window still held the five and a half minutes of errors, and the 6 hour
window held the same few minutes of history. So the page rule was still
true, and the page was still firing. The ticket rows read still longer
windows and stayed true for the same reason.

It is the second row, not a stale alert and not a faulty short window. With
long healthy history the 6 hour window would dilute the errors: 5 percent
errors for 330 seconds in a 6 hour window of steady traffic is
0.05 x 330 / 21,600 = 0.00076, under the 0.006 that row 2 needs. The lab's
cluster has no such history.
In the offline test of step 6, with three clean days behind it, the page was
gone 30 minutes after recovery. The errors had left the 30 minute window by
then, so row 2 was false too. The lab on the cluster did not wait that long.

## Production notes

> **In production:** write one SLO per user journey, not one per service. A
> catalog page that loads is a journey. A request count for one pod is not.
> The lab's two SLOs are availability and latency for the catalog. A journey
> SLO says what the user saw, and a service SLO says what the process did. The
> two can disagree.

> **In production:** a window longer than your data is a guess. The lab's 1
> day and 3 day windows were made of minutes. Before you page on a long
> window, check that the series has that much history, and keep the retention
> to match: Prometheus keeps 15 days by default when no retention flag is set
> ([storage][prom-storage]), so a 30 day budget rule needs retention raised.

> **In production:** record one rule per window and generate them. The
> alerts, the dashboard and the policy rules then read the same series, and a
> reviewer reads a spec, not 34 rules.

> **In production:** review SLOs and their alert expressions like code. Keep
> the spec in version control, run `sloth validate` and `promtool test rules`
> in the pipeline, and require a second reader for a change. A changed
> objective changes what the team is paged for, and a loosened threshold is a
> security-relevant change to the team's posture as much as a loosened
> admission rule.

> **In production:** route alerts by label. The page and the ticket carry a
> `severity` label, and the policy alerts carry a `policy` label. Alertmanager
> routes on those labels, so the right team gets the page and the ticket goes
> to a queue. The lab runs no Alertmanager, so check the routing on your
> cluster.

> **In production:** give the error budget policy an owner and a review date,
> and read the date. The policy says what the team stops doing when the budget
> is spent. A policy with no owner is one nobody enforces. The dated, owned
> record is the habit that [05.09][c0509] teaches for exceptions, and it
> fits here.

> **In production:** budget the dependencies. A catalog SLO can be spent by a
> database the catalog calls. If a dependency has its own SLO, the service's
> budget has to leave room for it, and the policy should say whose budget a
> failure spends.

## Quick Reference

Check a rule file before you load it, and test it before you trust it:

```bash
promtool check rules hand.rules.yaml
promtool test rules hand.test.yaml
```

Validate a Sloth spec, generate the rules, and validate an OpenSLO file:

```bash
sloth validate -i slo.yaml --no-log
sloth generate -i slo.yaml -o sloth.rules.yaml --no-log
oslo validate -f openslo.yaml
```

The arithmetic, with the 99.9 percent figures from the lab:

| Quantity | Formula | Lab example |
|---|---|---|
| Budget fraction | 1 - SLO | 1 - 0.999 = 0.001 |
| Burn rate | error ratio / budget fraction | 0.0144 / 0.001 = 14.4 |
| Error ratio threshold | burn rate x budget fraction | 14.4 x 0.001 = 0.0144 |
| Budget spent | burn rate x window / period | 14.4 x 1 h / 720 h = 2% |
| Hours to spend it all | period / burn rate | 720 / 14.4 = 50 |

A page row of the multi-window rule. Take the burn rate and the two windows
from the table in "Burn-rate alerts with exact windows":

```yaml
# A fragment: one row of a page rule. Join the rows with "or".
expr: |
  (<long window ratio> > (<burn rate> * <budget fraction>)
   and <short window ratio> > (<burn rate> * <budget fraction>))
labels:
  severity: page
```

The gate's condition. It fails when the query returns nothing:

```yaml
# A fragment: the metric of an AnalysisRun, without its provider.
metrics:
  - name: burn-rate
    count: 3
    failureLimit: 0
    successCondition: len(result) > 0 && result[0] < 1
```

The full `AnalysisRun`, with its provider and query, is under "Tying the
budget to a rollout gate".

## Test your understanding

**1. Why is 14.4 the page threshold for a 99.9 percent SLO over 30 days, and
how much budget has gone when it fires?**

<details markdown="1">
<summary>Answer</summary>

It is the burn rate that spends 2 percent of the budget in one hour: 14.4 x 1
h / 720 h = 2 percent (step 4). The error ratio at that burn rate is 14.4 x
0.001 = 0.0144. When the 1 hour ratio is above 0.0144, then with steady
traffic at least 2 percent of the 30 day budget went in that hour. At 14.4 the
whole budget would last 50 hours.

</details>

**2. The same day reads 0.04 percent of requests failed and 96 percent of
minutes good. Which would you put in the SLO, and when?**

<details markdown="1">
<summary>Answer</summary>

Both are right, and they answer different questions (step 8). The
request-based ratio, 0.0004, weights busy minutes, so an hour with 10 requests
a minute barely moves it. The window-based share, 0.96, weights every minute
the same, so that hour counts as 60 bad minutes. Use the request-based SLI for
availability and latency, where the service counts events. Use the
window-based SLI for freshness, or when a quiet hour matters as much as a busy
one. A window-based target above 96 percent would fail on that day.

</details>

**3. What does the 5 minute window do that the 1 hour window cannot? Use the
counts from step 21.**

<details markdown="1">
<summary>Answer</summary>

It stops the alert when the errors stop. 228 seconds after the errors
stopped, the 5 minute count above 14.4 x 0.001 was 0, and the 1 hour count was
still 1. The 1 hour window still held the errors and would for most of an
hour, so on its own it would keep the page firing after recovery. The long
window proves the burn was real, and the short window proves it is still
happening.

</details>

**4. In step 21 the 5 minute window was clear and the page was still firing.
Is the short window wrong?**

<details markdown="1">
<summary>Answer</summary>

No. The page has two rows. Row 1, 1 hour and 5 minutes, was false because the
5 minute window cleared. Row 2, 6 hours and 30 minutes, was true because the
30 minute count and the 6 hour count were both 1, above 6 x 0.001. A lab
cluster holds minutes of history, so the long windows are made of the same
few minutes. The script did not wait for the page to clear, so that is not
shown on the cluster. The offline test in step 6 shows the page gone 30
minutes after recovery.

</details>

**5. Sloth read the OpenSLO file and produced no alerts. Where do the alerts
come from, and why does that matter for a portable spec?**

<details markdown="1">
<summary>Answer</summary>

Sloth's OpenSLO support is `v1alpha` only, with no alerting
([Sloth OpenSLO][sloth-openslo]). Step 13 shows 15 recording rules and 0 alert
rules. The alerts come from Sloth's own spec, which has the `alerting` block
(30 recording rules and 4 alert rules in step 11), or from rules you write and
test yourself. A portable file moves the objective between tools but not the
page. A file that validates does not mean the consuming tool can use all of
it. Check what the tool produced.

</details>

**6. Security: the gate failed on a series that does not exist. What in the
manifest makes it fail closed, and what does the captured output show?**

<details markdown="1">
<summary>Answer</summary>

The `successCondition` is `len(result) > 0 && result[0] < 1`. The first clause
is false for an empty result, so the measurement fails. Step 18b shows it: the
`gate-nodata` run is `Failed`, with the measurement `Failed []`. A gate
without that clause would face an empty list at `result[0]`. The lab did not
run that case, so do not guess what Argo does. [15.06][c1506] notes that the
Argo documentation does not describe an unguarded `result[0]` on an empty
array, and says not to rely on one. Keep the length check in your own
template, and test it against a series that does not exist, so a renamed
metric stops a release instead of letting it through.

</details>

**7. The policy alert `CatalogBudgetSpent` fired at 120 percent of the budget.
Who freezes the release, and what makes that more than a convention?**

<details markdown="1">
<summary>Answer</summary>

The alert is a signal. It carries `policy: freeze-risky-change`, which names
the action, but it does not stop a deploy. The owner named in the policy
document decides, and the document says what stops: all changes except P0 and
security fixes, in the Workbook's example. What makes it more than a
convention is that the policy is a reviewed file with an owner and a date, the
trigger is a tested rule, and a gate can read the signal. The lab's gate reads
the burn rate, not the budget-spent series, and the lab did not wire the
policy alert into a pipeline. That is a step you take on your own cluster.

</details>

## Further reading

- [Implementing SLOs][wb-impl], the SRE Workbook, for the SLI specification,
  its implementation and what an error budget policy should say.
- [Alerting on SLOs][wb-alert], the SRE Workbook, for the burn-rate table and
  the short window guideline.
- [Error budget policy][wb-policy], the SRE Workbook, for an example policy
  and its escalation.
- [SLO monitoring][gcp-slo], Google Cloud, for request-based and
  window-based SLIs.
- [Sloth](https://sloth.dev/), for the spec formats and the generated rules.
- [OpenSLO][openslo], for the portable spec and its versions.
- [Argo Rollouts analysis][argo-analysis], and the
  [Prometheus provider][argo-prom], for the gate and its vector result.
- [Unit testing for rules][prom-unit], for `promtool test rules` and the
  `a+bxn` notation.

[c0601]: 01-observability-metrics.md
[c0605]: 05-reliability-and-disruptions.md
[c0509]: ../05-security/09-running-security-on-a-platform-team.md
[c1309]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md
[c1506]: ../15-day-to-day-production-ops/06-progressive-delivery-in-production.md
[promtool-rel]: https://github.com/prometheus/prometheus/releases/tag/v3.16.0
[prom-sums]: https://github.com/prometheus/prometheus/releases/download/v3.16.0/sha256sums.txt
[sloth-rel]: https://github.com/slok/sloth/releases/tag/v0.16.0
[sloth-sums]: https://github.com/slok/sloth/releases/download/v0.16.0/checksums.txt
[sloth-30d]: https://github.com/slok/sloth/blob/v0.16.0/internal/alert/windows/google-30d.yaml
[sloth-intro]: https://sloth.dev/introduction/
[sloth-openslo]: https://sloth.dev/specs/openslo/
[sloth-example]: https://github.com/slok/sloth/blob/v0.16.0/examples/openslo-getting-started.yml
[sloth-k8s]: https://sloth.dev/specs/kubernetes/
[oslo-rel]: https://github.com/OpenSLO/oslo/releases/tag/v0.13.0
[openslo]: https://openslo.com/
[pyrra]: https://github.com/prometheus-community/pyrra
[wb-impl]: https://sre.google/workbook/implementing-slos/
[wb-alert]: https://sre.google/workbook/alerting-on-slos/
[wb-policy]: https://sre.google/workbook/error-budget-policy/
[gcp-slo]: https://docs.cloud.google.com/stackdriver/docs/solutions/slo-monitoring
[argo-analysis]: https://argo-rollouts.readthedocs.io/en/stable/features/analysis/
[argo-prom]: https://argo-rollouts.readthedocs.io/en/stable/analysis/prometheus/
[argo-1-11]: https://github.com/argoproj/argo-rollouts/releases/tag/v1.11.0
[alertmanager]: https://prometheus.io/docs/alerting/latest/alertmanager/
[prom-unit]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[prom-rec]: https://prometheus.io/docs/prometheus/latest/configuration/recording_rules/
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[prom-storage]: https://prometheus.io/docs/prometheus/latest/storage/
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48681318701
