# Platform alerting and Prometheus at scale

> An alert path can fail for days and look healthy. This chapter makes the
> silence itself an alert, and it keeps the cost of metrics, the number of
> series, under a limit that a release cannot quietly break. The lab renders
> the kubernetes-mixin to plain rule files, makes alerts fire and resolve on
> purpose, and runs one Prometheus without an operator.

**Estimated time:** ~40 min read · ~25 min hands-on (the recorded lab run took
1,337 s)

**Tier:** A, a kind cluster that the lab script creates and deletes. Run it
only on a machine you own.

**Prerequisites:** [Part 06 ch.01](01-observability-metrics.md): scraping and
the operator install · [Part 06 ch.07](07-slos-and-error-budgets.md): burn
rates and SLOs · [Part 02 ch.03](../02-networking/03-dns-and-discovery.md):
CoreDNS and `ndots` · [Part 02 ch.06](../02-networking/06-network-policies.md):
default-deny · [Part 01 ch.01](../01-core-workloads/01-pods.md#baseline): the
baseline every Pod in the lab carries

**You'll know after this:**

- render the kubernetes-mixin to plain rule files, and say which of its
  alerts page and which open a ticket
- draw the five hops from a scrape target to a receiver, and name the hop
  that fails silently when nobody checks it
- add a Watchdog alert and route it to a dead man's switch that alerts when
  the Watchdog stops arriving
- prove a rule with `promtool test rules` before any cluster exists
- explain why the series count, not the sample count, sets the memory cost
- find a label that multiplies series, drop it at relabel time, and cap the
  damage with `sample_limit`
- read a blackbox probe next to the app's own `up`, and say what each one
  shows
- name the control for each of seven threats that this platform leaks or goes
  quiet through

<!-- tags: observability, prometheus, alertmanager, watchdog, cardinality, devsecops -->

## Why this exists

[06.01](01-observability-metrics.md) installs the full kube-prometheus-stack.
It finished on a runner with about 16 GiB of memory, and an earlier attempt
on a lab host with about 3 GiB to spare did not: Helm gave up on Grafana
after eight minutes, and the chapter records that. The lesson here is that
platform alerting costs memory, and it costs the attention of the people who
get paged. This chapter does not repeat that story.

This chapter takes the other route. It renders plain rule files from the
[kubernetes-mixin](https://github.com/kubernetes-sigs/kubernetes-mixin), and
it runs one Prometheus StatefulSet. There is no operator and no Grafana. Every
object that makes an alert fire is a file or a manifest the reader can open
and read, so nothing is hidden behind a controller.

The alerts in the guide so far are about the Bookstore. This chapter adds the
alerts a platform needs under any workload: the mixin's rules for the control
plane, nodes, storage and workloads, a Watchdog, a probe from outside, and the
guards that keep Prometheus itself alive (`sample_limit`, a relabel drop).
The mixin does not ship a Watchdog rule, so the chapter writes one by hand,
with five more that the mixin lacks.

## Mental model

A metric alert crosses five hops. Each one can fail, and most of them fail
without an error on any screen:

1. **Target.** The process serves `/metrics`. When it is down, `up` drops
   to 0. When it is gone from service discovery, the series is missing, and
   only an `absent()` rule sees that.
2. **Prometheus.** It scrapes the target and stores the samples.
3. **Rule.** A rule file evaluates an expression on a fixed schedule.
4. **Alertmanager.** It groups, silences and routes the alert.
5. **Receiver.** A pager, a ticket queue or a webhook, where a person or a
   system acts on it.

Any hop can break without a message. A target that disappears produces no
alert unless a rule is written to notice it. A receiver that drops webhooks
leaves no trace inside the cluster. For that reason the chapter adds a
Watchdog. The Watchdog is an alert that always fires. Its
[runbook](https://runbooks.prometheus-operator.dev/runbooks/general/watchdog/)
says: "This alert is always firing, therefore it should always be firing in
Alertmanager and always fire against a receiver". In production the
Watchdog goes to a receiver outside the cluster, a dead man's switch, which
alerts when the Watchdog stops arriving. The lab's stand-in sits inside the
cluster, and drill 4 says what that does and does not prove. With a real
switch, the whole alert path is tested on every evaluation cycle, and a
silent path becomes a page.

The cost of metrics is the series count, not the sample count. A series is one
unique combination of a metric name and its labels. Prometheus keeps the
newest series in memory, in the head block, until they are compacted into
two-hour blocks. The write-ahead log protects them until then. Local storage
is not clustered or replicated, so one Prometheus is a single point of
failure for alerting. The HA pair and the long-term stores are compared in
[13.09, Which long-term store][lt]. This chapter adds no new claim about
them.

Each new label value on a metric adds series, and the memory follows the
series. In the lab, one release that added a `user_id` label raised the head
series from 52,209 to 56,518. About 4,000 of the 4,309 are the counter's new
series, and the rest came with the rollout. The release was small, and the
cost was not.
The threats and the diagram below cover that case.

## Threats and controls

Each threat below is specific to this platform. The controls are the ones this
chapter teaches. The last column says where the control is shown working.

| Threat | Control this chapter teaches | Goes deeper |
|---|---|---|
| The alert path fails silently | Watchdog, routed to a dead man's switch | Drill 4 below |
| An unbounded label, such as a user id, multiplies series. It is also personal data in metrics | Relabel drop, `sample_limit`, and a TSDB audit of series count | Steps 9 to 11 below |
| A control-plane metrics port is bound to 0.0.0.0 | A token with `get` on `/metrics` (403 without, 200 with), and an egress allow list for the one namespace that scrapes | Steps 4b and 6a below, [02.06](../02-networking/06-network-policies.md) |
| The Prometheus lifecycle API is on, so anyone who can reach it can reload | Lifecycle API off: `/-/reload` returns 403, and a restart loads a new config | Step 6c below |
| node-exporter needs `hostNetwork`, which `restricted` forbids | One DaemonSet in a namespace lowered to `privileged`, with `audit` and `warn` at `restricted`, and a registry entry | [05.09](../05-security/09-running-security-on-a-platform-team.md) |
| kube-state-metrics can read more than it needs | A ClusterRole that lists 14 resources and no Secrets, and `kubectl auth can-i` to prove it | Step 5a below, [05.01](../05-security/01-authn-authz-rbac.md) |
| A broken network route to the app goes unseen | A blackbox probe from another namespace, read through `probe_success` | Step 12a below |

The control-plane row relies on a lab shortcut. The lab scrape config sets
`insecure_skip_verify`, so Prometheus does not check the scheduler's serving
certificate. That setting is lab-only. Do not copy it, because it turns off
the check that the scraper reached the real scheduler.

## Diagrams

### The alert path from scrape to receiver (Mermaid)

```mermaid
flowchart LR
  subgraph targets["Targets"]
    kubelet["kubelet and cAdvisor"]
    ksm["kube-state-metrics"]
    ne["node-exporter"]
    app["app /metrics"]
  end
  prom["Prometheus<br/>scrape and rules"]
  am["Alertmanager"]
  page["/page receiver"]
  ticket["/ticket receiver"]
  wd["/watchdog receiver"]
  dms["/deadman<br/>lab: in the cluster<br/>production: outside it"]
  lt["13.09: HA pair and<br/>long-term store, not built here"]:::dashed

  kubelet --> prom
  ksm --> prom
  ne --> prom
  app --> prom
  prom -->|alerts| am
  am --> page
  am --> ticket
  am -->|Watchdog| wd
  wd -.->|stops arriving| dms
  prom -.-> lt

  classDef dashed stroke-dasharray:5 5
```

### Why one label multiplies series (ASCII)

```
  bookstore_http_requests_total: one series per unique label set

  before the release:   route (4) x code (2)                     =     8
  after the release:    route (4) x code (2) x user_id (500)     = 4,000
                                                                  ########

  bookstore_orders_total: status (paid, failed, pending)         =     3
                                                                  #

  The user_id label multiplies the counter by 500. The orders counter, with
  no such label, stays at 3. In the lab the whole head went from 52,209 to
  56,518 series after the release.
```

## The alert baseline a cluster needs

A cluster needs alerts before it needs dashboards. An alert is the signal
that wakes someone up, and a missing alert stays missing until somebody
notices the silence. This section builds the baseline the lab runs. First
come the upstream Kubernetes alerts, rendered to plain rule files. Then come
the few rules that upstream does not cover, each with a decision about who
it wakes.

### The mixin, and where it lives now

The Kubernetes alerts come from kubernetes-mixin. A mixin is a set of
Prometheus alerting and recording rules, written in Jsonnet, that a project
publishes for its own components. You keep the rules as code, change a
threshold in one place, and render the result into rule files.

The project has moved. It now lives at
[kubernetes-sigs/kubernetes-mixin][mixin], transferred from
`kubernetes-monitoring/kubernetes-mixin`. The old URLs redirect, and the
repository is not archived. The move is tracked in
[KEP-5905](https://www.kubernetes.dev/resources/keps/5905/), which is STABLE.
It was alpha in v1.37 and stable in v1.38.

The latest release, checked on 2026-12-12, is version-1.6.0, published
2026-12-10. The lab pins the tag at commit `a819073e9cfa`. Check out the same
tag and confirm the commit before you render anything, so your rule files
match the ones in this section. The release list is on the
[releases page](https://github.com/kubernetes-sigs/kubernetes-mixin/releases).

### Rendering it without an operator

The lab renders the rules with the `jsonnet` binary from go-jsonnet v0.22.0.
Nothing else is installed. There is no Prometheus Operator, no Grafana and
no jsonnet-bundler. The mixin's only dependency is grafonnet, which builds
the dashboards. The alert and rule files do not use it, so there is no
vendor directory to install.

Two jsonnet expressions do the work, and step 2 below runs them from the
mixin checkout. The expression
`std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)` becomes
the alert file, and the same expression with `prometheusRules` becomes the
recording rule file. The `-S` flag prints the string as it is, so
the output is YAML. The etcd mixin renders the same way, from its own
`contrib/mixin` directory, into a third file. The rendered files are 987
lines of alerts, 744 lines of recording rules and 157 lines of etcd alerts.
If your counts differ, check the tag and the commit before you go on. The
[README](https://github.com/kubernetes-sigs/kubernetes-mixin#readme) has a
`make generate` target that builds the alerts, the rules and the dashboards
in one step. Teams that deploy through Helm may prefer `helm template` of the
chart and a lift of the PrometheusRule specs. This chapter names that route
and does not run it.

Next, `promtool check rules` reads the files. Step 3 checks the two alert
files and the lab's own `platform.rules.yml` in one run, and all three pass:
65 alerts in the Kubernetes file, 15 in the etcd file and 6 in the lab's own
file.

The recording rule file is different. Step 3a runs `promtool` on it alone,
and its default `duplicate-rules` lint reports one finding, on the metric
`code_verb:apiserver_request_total:increase1h`. The lint says the duplicate
"might cause inconsistency while recording expressions". The command still
exits 0, because `--lint-fatal` is false unless you set it. With
`--lint=none` the same file reports `SUCCESS: 72 rules found`. A pipeline that
checks only the exit code passes this file without a word. Read the output,
decide whether you keep the finding, and set `--lint-fatal` in CI only if you
want the build to stop on it.

### What each group covers: page or ticket

The alert file holds 65 alerts in 10 groups. Step 2a counts each group's
alerts by severity with `jq`, and the table below is that output with a
total row added up from the rows above it. Read the columns as alerts, then
critical, warning and info.

| Group | Alerts | Critical | Warning | Info |
|---|---|---|---|---|
| kubernetes-apps | 17 | 0 | 17 | 0 |
| kubernetes-resources | 8 | 0 | 5 | 3 |
| kubernetes-storage | 5 | 3 | 2 | 0 |
| kubernetes-system | 2 | 0 | 2 | 0 |
| kube-apiserver-slos | 4 | 2 | 2 | 0 |
| kubernetes-system-apiserver | 7 | 2 | 5 | 0 |
| kubernetes-system-kubelet | 16 | 3 | 10 | 3 |
| kubernetes-system-scheduler | 2 | 1 | 1 | 0 |
| kubernetes-system-controller-manager | 2 | 1 | 1 | 0 |
| kubernetes-system-kube-proxy | 2 | 1 | 1 | 0 |
| **Total** | **65** | **13** | **46** | **6** |

The severity label decides where an alert goes. Routing lives in Alertmanager,
not in the rules. In the lab, critical alerts go to `/page`, and warning and
info alerts go to `/ticket`. A critical alert inhibits the warning with the
same alertname, namespace and persistentvolumeclaim, so one problem does not
open two records. Of the 65 Kubernetes mixin alerts, 13 can page and 52 open a
ticket. The etcd mixin adds 6 critical alerts (etcdInsufficientMembers,
etcdNoLeader, the critical etcdHighNumberOfFailedGRPCRequests,
etcdGRPCRequestsSlow, the critical etcdHighFsyncDurations and
etcdDatabaseQuotaLowSpace), and the lab's own BlackboxProbeFailed is critical
too. All of them route to `/page`.

The inhibit rule matches on more than the alertname on purpose. With
`equal: [alertname]` alone, one critical KubePersistentVolumeFillingUp for one
claim would mute the warning ticket for every other claim, because only the
alertname has to match. Name the labels that identify the object, as the
kube-prometheus defaults do with the namespace. A label that is missing on
both alerts counts as equal, so for alerts without namespace or claim labels
(the certificate-expiry alerts, for example) add the label that identifies the
object, such as `instance` or `node`, or scope the rule with `source_matchers`
on the alertname.

The 13 critical alerts, read from the mixin's
[alert sources at the pinned tag][mixin-alerts], are:

- storage: KubePersistentVolumeFillingUp,
  KubePersistentVolumeInodesFillingUp and KubePersistentVolumeErrors
- API server: the two critical windows of KubeAPIErrorBudgetBurn, the critical
  variant of KubeClientCertificateExpiration, and KubeAPIDown
- kubelet: KubeletClientCertificateExpiration,
  KubeletServerCertificateExpiration and KubeletDown
- scheduler, controller manager and kube-proxy: KubeSchedulerDown,
  KubeControllerManagerDown and KubeProxyDown

Every alert in the workloads group (`kubernetes-apps`) is a warning, so a
crash-looping Pod opens a ticket and never pages. Drill 2 shows that.

Severity is a decision, not a fact about the cluster. `KubeNodeNotReady` is a
warning in this mixin, so in the lab a node that goes NotReady opens a ticket
and does not page anyone. Many teams want that to page. If you want it to,
make that change on purpose and record it, instead of inheriting the upstream
severity without looking.

### What the mixin leaves out

The mixin covers the Kubernetes components. It does not cover everything a
platform team has to watch. The gaps are:

- **etcd.** etcd keeps its own alerts, in the
  [`contrib/mixin` in etcd-io/etcd][etcd-mixin]
  at v3.7.4. That mixin renders 15 alerts, and its default selector is
  `job=~".*etcd.*"`. The lab renders it as a second file, as shown above.
- **Watchdog.** The mixin has no always-firing heartbeat. See the Watchdog
  section below.
- **Node exporter.** The kubernetes-mixin ships no node-exporter alerts. Host
  health has its own maintained rules, in the
  [node-mixin][node-mixin] (`docs/node-mixin` in prometheus/node_exporter):
  filesystem, network, clock, file descriptor and conntrack alerts.
- **Prometheus itself.** Nothing in the kubernetes-mixin alerts on Prometheus
  failing to scrape or evaluate. The [prometheus-mixin][prom-mixin]
  (`documentation/prometheus-mixin` in prometheus/prometheus) does, for
  example PrometheusRuleFailures, PrometheusNotConnectedToAlertmanagers and
  PrometheusScrapeSampleLimitHit.
- **Probes and DNS.** Nothing checks an endpoint from outside the cluster or
  the CoreDNS failure ratio.

The lab fills some of these gaps with six rules in `platform.rules.yml`,
shown in full in step 3. Each rule carries a severity, and the severity
sends it to `/page` or `/ticket` in the same way as the mixin's rules.
Two of the six are teaching copies of upstream rules.
NodeConntrackTableFilling has the same expression as the node-mixin's
NodeHighNumberConntrackEntriesUsed, `(node_nf_conntrack_entries /
node_nf_conntrack_entries_limit) > 0.75`, and ScrapeSampleLimitHit does the
job of PrometheusScrapeSampleLimitHit. They are written by hand here so you
can read every line. In production, adopt the upstream mixins rather than
keep your own copies of rules that someone already maintains.

| Rule | Fires when | `for` | Severity | Route |
|---|---|---|---|---|
| Watchdog | always (`vector(1)`) | none | none | `/watchdog`, repeat_interval 20 s |
| TargetDown | `up == 0` | 5m | warning | `/ticket` |
| BlackboxProbeFailed | `probe_success == 0` | 2m | critical | `/page` |
| NodeConntrackTableFilling | entries over 75 percent of the limit | 5m | warning | `/ticket` |
| CoreDNSServfailRatioHigh | SERVFAIL over 5 percent of answers | 10m | warning | `/ticket` |
| ScrapeSampleLimitHit | a scrape failed on `sample_limit` | 5m | warning | `/ticket` |

The decision behind each row is the same. A person is woken only when a user
is already affected or about to be: a probe from outside fails, or a volume is
about to fill. A condition that can wait for working hours opens a ticket.

### Down is not absent

Three control-plane alerts watch for a target that disappears, and they do
not fire when a target is merely down. These are KubeSchedulerDown,
KubeControllerManagerDown and KubeAPIDown. Each one is written as
`absent(up{job="..."})`, for example `absent(up{job="kube-scheduler"})`.

`absent(v)` returns a value only when the selector matches no series at all.
The [Prometheus functions page][prom-absent]
describes it that way. A target that is down still has its `up` series, with
the value 0, so `absent()` returns nothing and the alert stays quiet. The
alerts that cover `up == 0`, such as KubeSchedulerInstanceUnreachable, catch
that case.

The scheduler is discovered as a Pod in `kube-system`. Remove its manifest
from the node, and its target leaves discovery. Then `absent()` has nothing
to match, and KubeSchedulerDown fires. The unit tests in step 3b check both
sides of the rule: the alert fires when the scheduler's series goes stale, and
stays quiet for a controller manager whose series is present with the value
0.

KubeProxyDown is the other case. On the lab's quiet cluster it fires,
because nothing scrapes kube-proxy, so `up{job="kube-proxy"}` never exists.
The alert does what its rule says, and it is useful only once something
scrapes kube-proxy. Decide whether you want that target before you route the
alert to a page. Step 7a shows it firing.

### Watchdog, and what notices its silence

The Watchdog is a rule that always fires. In the lab it is `vector(1)` with
severity `none`, and its route sets `repeat_interval` to 20 seconds.
Alertmanager sends only on its `group_interval` ticks, which the lab sets to
10 seconds, and the recording shows the Watchdog reaching the receiver every
30 seconds. It has one job: prove that the alert pipeline still reaches the
receiver. The [upstream runbook][watchdog-runbook] says:

> This alert is always firing, therefore it should always be firing in
> Alertmanager and always fire against a receiver

Because it always fires, it has no severity that pages or opens a ticket
(the lab gives it `none`). Its value is the silence. A receiver that stops
hearing it must notice, and something outside the alert pipeline has to do
the noticing. The runbook names an external
integration such as PagerDuty's DeadMansSnitch, which alerts when the
heartbeat stops.

The lab's `/deadman` endpoint is an in-cluster stand-in. It checks the time
since the last Watchdog. It runs in the same cluster as the pipeline it
watches, so the cluster can fail and take the check down with it. An
in-cluster switch shows that the check logic works. It proves little about
whether anyone gets paged. Treat it as a test of the check, and keep the real
watcher outside the cluster.

The lab cuts every `for` to 30 seconds for this test. That is a lab setting,
not a production value. Step 7a lists what fires on a quiet one-node cluster
with that setting. Only two alerts do: Watchdog, which should, and
KubeProxyDown, for the reason given above. Any other alert on a quiet cluster
is a finding to read, not noise to silence.

## Platform SLOs for the control plane

An SLO turns control-plane behaviour into a number you can budget against.
The mixin ships one for the API server. This section reads it, shows how to
change it, and names two more candidates. The method behind an SLO, and how
to write an error budget policy, is in
[chapter 06.07](07-slos-and-error-budgets.md). Here you see only what the
mixin records and how it is tuned.

The default API server SLO has a target of 0.99 over 30 days. It watches the
budget through four burn-rate windows. A short window with a high factor
catches a fast burn. A long window with a low factor catches a slow leak.

| Windows | Factor | Severity |
|---|---|---|
| 1h / 5m | 14.4 | critical |
| 6h / 30m | 6 | critical |
| 1d / 2h | 3 | warning |
| 3d / 6h | 1 | warning |

To change the target, set it in your copy of the config:
`_config+:: { SLOs+: { apiserver+: { target: 0.999 } } }`. Step 2b renders
the same mixin with that override and greps the first 1h burn-rate rule. The
first line it prints is the default render, at 99 percent. The second is the
override, at 99.9 percent. The threshold drops by the same factor as the
budget: the error budget at 99 percent is 0.01 and at 99.9 percent it is
0.001, so `14.40 * 0.01000` becomes `14.40 * 0.00100`. A tighter target means
a lower threshold, which means the alert fires on a smaller burn.

The mixin records the series that feed these alerts. Step 8 groups them by
name on a fresh cluster. The burn-rate series run from 5m to 3d:
`apiserver_request:burnrate5m`, then the 30m, 1h, 2h, 6h, 1d and 3d windows.
`cluster_quantile:apiserver_request_sli_duration_seconds:histogram_quantile`
is the API server latency quantile per cluster, computed from the request
duration histogram. In step 8, the number after each name is how many series
carry that name, and the last line is the sum of
`apiserver_request:burnrate5m` on this quiet cluster, which is 0.

Two more SLOs are worth a platform team's time: node readiness, and Pod start
latency. The mixin has alerts for both signals (KubeNodeNotReady,
KubeNodeReadinessFlapping and KubeletPodStartUpLatencyHigh), but it records no
SLO for either, and this chapter defines none. Each needs an agreed
definition of a good event and a bad event before anything is recorded.

Do not alert on a 30-day availability series on a fresh Prometheus. A
30-day window has no value until 30 days of data exist, so the series is
empty until then.

## Prometheus at scale

Prometheus keeps one series for every distinct combination of a metric name
and its labels. A release that adds a label with many values can multiply the
series in one afternoon, and the server pays for each one in memory and on
disk. This section shows how to see that happen, how to stop it, and how to
size the server from what it holds.

### What a series costs

[06.01](01-observability-metrics.md) introduces the label-cardinality rule.
This section measures it.

The newest samples of every series sit in memory, in the head block. Each
sample is also written to a write-ahead log (WAL) first, so a restart can
replay what was not yet compacted. Local storage is not clustered or
replicated: one Prometheus server holds its own data, and a lost disk takes
the data with it unless something else keeps a copy. The
[storage documentation](https://prometheus.io/docs/prometheus/latest/storage/)
states both points.

The cost follows the number of series, not the number of requests. A new
label value for each user adds a new series for each user.

A user id label is a cost problem and a privacy problem. Each value identifies
a person, so the label is personal data in the metrics store as well as a
source of series. The fix belongs in the application: the metric keeps the
route and the status code, and the user id stays out of its labels. Prometheus
can drop a label after the scrape, but the app has already exposed it by then.

### Finding an explosion

Start with the TSDB status endpoint. `GET /api/v1/status/tsdb` returns the
series count for each metric name and the number of distinct values for each
label. Its `limit` parameter sets how many rows come back: the default is 10
and the maximum is 10000. The [HTTP API documentation][prom-api] lists the
other fields.

In the lab, a release sets `USERS=500` on the catalog Deployment, and the
request counter of the `bookstore` job gains a `user_id` label with 500
values (step 9a). One scrape then returns 4003 samples instead of 11, and the
head grows from 52,209 to 56,518 series. Step 9b runs the audit. Two outputs
point at the same place. In the list of labels by distinct values, `user_id`
comes second with 500, behind `__name__` itself. And
`bookstore_http_requests_total` is the metric with the most series in the
bookstore job, 4000 by the `topk` query, while the endpoint reports 4008. The
gap of 8 equals the series the counter had before the release (4 routes times
2 status codes), which the head may still hold. The lab did not check that
this is the whole reason, so read the endpoint's count as the head's view and
the query's count as the live one.

Run the audit by hand when something looks wrong, and run it on a schedule as
well, since a new label shows up first as a jump in the count by metric name.

### Containing it: relabel, then sample_limit

Two controls stop a bad release from taking the server down. Use them in
order.

The first is a relabel rule that drops the one metric while the application
is fixed. `metric_relabel_configs` runs after the scrape and before storage,
so the dropped samples never reach the head. This rule drops a sample of
`bookstore_http_requests_total` only when it carries a `user_id` label, which
joins the metric name and the label value with `;` and matches on both. As a
fragment of the job's scrape config:

```yaml
scrape_configs:
  - job_name: bookstore
    metric_relabel_configs:
      - source_labels: [__name__, user_id]
        regex: 'bookstore_http_requests_total;.+'
        action: drop
```

Step 10 loads it. The scrape still receives 4003 samples from the
application, and 3 are left after relabeling: the three order counters. The
per-user series of one metric are gone and the rest of the job keeps
reporting. The loss is one metric's per-user detail.

The second control is a hard stop. `sample_limit` sets the most samples one
scrape may keep. The [configuration reference][prom-config] says that if more
than this number of samples are present after metric relabeling, the entire
scrape is treated as failed, and 0 means no limit. For the lab, the relabel
rule is removed and the limit is set to 500 while the release still runs:

```yaml
scrape_configs:
  - job_name: bookstore
    sample_limit: 500
```

Step 11 shows what that does. The scrape fails as a whole: `up` for the job
is 0 and `lastError` reads "sample limit exceeded". Both sample counts read
4003, because nothing was dropped before the limit was checked. The signals
to watch are these:

- `up`, which is 0 for a target whose scrape failed.
- `scrape_samples_scraped` and `scrape_samples_post_metric_relabeling`, the
  count the target exposed and the count left after metric relabeling. The
  limit is compared with the second.
- `prometheus_target_scrapes_exceeded_sample_limit_total`, a counter that
  rises each time a scrape hits the limit.
- The platform alert `ScrapeSampleLimitHit`, built on that counter. `increase()`
  needs two samples of the counter in its window, with a rise between them.
  In the lab it routes to a ticket, not a page (step 11a).

The two controls differ in what they cost. The relabel drop loses one
metric's per-user series, and the job keeps its other series. The sample
limit loses the whole target: the scrape is discarded, so none of its series
are written, and `up` reads 0. Step 11b shows that only the bookstore job
failed. The hard stop stays in place after the release is rolled back (step
11c), so the next release that is too large fails the same way. The limit is
a guard, not a fix. Keep it on every job that exposes user-driven values, and
fix the label in the application.

### Sizing memory from head series

The head series count is the number to size from, because the head block
lives in memory. The lab recorded these figures. It took no resident-memory
reading before the release, so it does not show how much of the 279 MiB the
extra 4,300 series cost:

- The head held 52,209 series before the release and 56,518 after it, about
  4,300 more, of which about 4,000 are the counter's new series. The 8 old
  series were already in the 52,209 and stay in the head until it is garbage
  collected. The head
  count at the end of the run was 52,689, but the two Prometheus restarts in
  steps 10 and 11 had emptied the data directory, so that is a young head.
- Prometheus resident memory was 279 MiB right after the release and 252 MiB
  at the end.
- The kind node container, which runs the control plane and every Pod, read
  1.122 GiB right after the release and 1.079 GiB at the end. These are the
  only two readings, so neither is a peak. The host limit shown by
  `docker stats` is 7.134 GiB.
- `/proc/pressure/memory` read `some avg300=0.00` for the host at the end,
  which says the host was not short of memory then. It says nothing about the
  rest of the run.

The plan for this chapter estimated about 1.8 GiB at the peak. Two readings
cannot confirm or refute that, because nothing sampled `docker stats` while
the cluster was created, during the two Prometheus restarts and their WAL
replay, or during the drills. Sample it during the run before you size a host
from this. Use the measured figures as a starting point, and recheck them on
your own cluster and your own series mix. The run did not measure retention
beyond its own 1,337 seconds. The data directory is an `emptyDir` that every
restart empties, so the 6-hour setting never kept anything across the two
restarts. The run also had no real query load and no real traffic. All of
these change the head and the memory, so measure them on a production server
before you size it. Where the memory goes inside the
process is a profiling question, and
[06.03, section 8c](03-tracing.md#profiling-pprof) shows how to read a heap
profile.

### Beyond one Prometheus

A single server is simple, and it is the right start for one cluster. Its
limits are that it is one failure domain and its data stays on its own disk.
The HA pair, two servers scraping the same targets with deduplication, is
built in [13.09, sections 8a to 8h][r-1309] and is not repeated here.

For alerts, Prometheus sends to Alertmanager, and an HA design needs the
Alertmanagers to form a cluster. The [Alertmanager README][am-ha] states the
rules:

- Clustering is on by default. The Alertmanagers gossip over the cluster
  port, 9094 by default, on both TCP and UDP. `--cluster.listen-address`
  sets the address, and an empty value turns the listener off.
- Each Alertmanager names the others with `--cluster.peer`, one flag per peer.
- Prometheus sends each alert to every Alertmanager. It does not pick one.
- Do not load balance traffic between Prometheus and its Alertmanagers. A
  load balancer would hand each alert to one instance.

The lab runs one Alertmanager replica with an empty
`--cluster.listen-address=`, so it shows the routing and not the gossip. The
chapter does not claim a clustered run.

Long-term storage is a separate question. Thanos (sidecar and receive),
Mimir and VictoriaMetrics cluster are compared, with sources, in
[13.09, Which long-term store][r-1309-store]. This chapter adds no claim
about them.

## Synthetic and network observability

Metrics from inside a workload say what the workload reports about itself. A
probe from outside says whether a user can reach it. The network can fail
while the workload reports itself healthy, so both views are needed.

### Probes from outside the workload

The blackbox exporter runs a probe on request. Prometheus calls its `/probe`
endpoint with a `target` and a `module`, and the exporter returns
`probe_success` of 1 when the probe succeeds and 0 when it fails. The scrape
config passes the target through relabeling, so each target becomes one
probe. The [exporter's configuration notes][bb-config] describe the
relabeling, and step 5 shows the lab's two probe jobs.

The lab probes the catalog's `/healthz` over HTTP and the cluster DNS server
over DNS. Step 12 shows both healthy. Step 12a then breaks the route on
purpose: it deletes one NetworkPolicy, `allow-blackbox`, so the probe can no
longer reach the catalog. `probe_success` goes to 0 and `BlackboxProbeFailed`
pages, while `up{job="bookstore"}` stays 1, because the catalog's own scrape
takes another route. Only the probe sees the broken route, and that is the
gap a probe closes.

The Prometheus Operator has a `Probe` resource that declares the same probes
as configuration. This chapter names it and does not run it.

### CoreDNS

CoreDNS serves its metrics through its
[metrics plugin](https://coredns.io/plugins/metrics/). The plugin listens on
`localhost:9153` by default. A Pod can scrape it here only because the kubeadm
Corefile sets `prometheus :9153`. The series to look at
first are the request count, the response count by `rcode`, and the request
duration histogram. The [cache plugin](https://coredns.io/plugins/cache/) adds
the cache entry and hit counters. Its misses counter is deprecated, so derive
misses from hits and requests.

Step 12b reads CoreDNS through a `[10m]` window, but Prometheus had restarted
about three minutes earlier, so the window holds only that data: 94 NOERROR
answers, 169 NXDOMAIN and 0 SERVFAIL in that time, and a p99 request duration
of 0.0009 seconds over the same short span.
A high NXDOMAIN count is not by itself a fault. A Pod that resolves a short
name tries each search domain in turn, and every miss is an NXDOMAIN. The
[DNS chapter](../02-networking/03-dns-and-discovery.md) explains the `ndots`
setting behind it, and the lab did not trace which names produced its 169. So
alert on the SERVFAIL share of all answers, as `CoreDNSServfailRatioHigh`
does, because a SERVFAIL means the server could not answer.

### Conntrack

The node exporter's conntrack collector reads the kernel's connection tracking
table. It is enabled by default on Linux, and it does nothing on a host without
netfilter. The
[node exporter's default collectors][ne-default]
say so. Inside a container, the collector needs host networking to see the
host's table. The Pod Security baseline forbids `hostNetwork` in a Pod, as the
[Pod Security Standards][pss]
list, so the exporter runs in a namespace the lab labels as a privileged
exception, and that exception needs its own reason and expiry.

Step 12b reads the table: 717 entries, a ratio of 0.0055 of the limit. The
lab never fills the table, so `NodeConntrackTableFilling` was loaded and
queried and did not fire. The kube-proxy sync metrics were not run in this
lab, so treat them as a next step, not a measured result.

## Hands-on: the alert baseline on a one-node cluster

**Run it with its script.** The blocks below show what
[labs/06-08.sh](../examples/security-lab/labs/06-08.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/06-08.sh`.

This lab builds the alert path on a cluster of its own: one kind node,
Prometheus, Alertmanager and a webhook receiver, with no operator. It renders
the kubernetes-mixin and the etcd mixin into plain rule files, checks them
with promtool, and then breaks the control plane on purpose to see which
alerts fire and which ones reach the receiver.

Part A is steps 1 to 8 and four drills. It builds the stack, loads the mixin
rules, and makes four alerts fire and resolve. Part B is steps 9 to 14. It
runs a bad release against the same Prometheus, and shows a relabel drop,
`sample_limit` and a failing probe. Steps that cause a failure are labelled
"deliberate". Every other step only reads.

Every manifest in the lab is shown in full, with the baseline from
[Part 01 ch.01](../01-core-workloads/01-pods.md#baseline) on each Pod.
Ordinary fields are not re-explained here. The fields that differ, and why,
are named where they appear. Run the lab only on a
machine you own.

### Lab header

This lab is Tier A: it makes its own kind cluster, `p06-08-alerts`, with one
node, in its own kubeconfig file, so no cluster of yours is touched. The
script is [labs/06-08.sh](../examples/security-lab/labs/06-08.sh), and the
recorded output is
[evidence/06-08.txt](../examples/security-lab/evidence/06-08.txt). It needs
Docker, jq, curl and git on the machine, and it fetches the other tools at
pinned releases. Run it only on a machine you own.

Versions, all pinned:

- Kubernetes v1.37.0 node image, kind v0.33.0 and kubectl v1.37.2
- Prometheus v3.16.0, with its promtool
- Alertmanager v0.35.1
- kube-state-metrics v2.21.0
- node-exporter v1.13.1
- blackbox-exporter v0.30.0
- go-jsonnet v0.22.0
- kubernetes-mixin version-1.6.0
- etcd mixin v3.7.4
- a Python 3.14 Alpine image

Each third-party image is pinned by digest, with its tag in a comment, in the
manifests below and in the script. The tools are pinned too. The script
checks the SHA-256 of kind, kubectl, promtool and jsonnet against the file
each project publishes, and it checks the two mixin checkouts by commit hash.

The transcript header reads "Local recording". The run was on the lab host: a
4-core laptop with about 7 GiB of memory, Docker 29.8.2 and kernel
7.0.0-38. Its line "No cluster was created for this run" is harness
boilerplate. This lab makes its own cluster, so the line does not apply.

Timing: the cluster was ready after 121 seconds, and the whole lab took 1,337
seconds. Four recordings on CI runners took 914 to 1,384 seconds, on earlier
revisions of the script.

Measured footprint, from the recording:

- The kind node container, which holds the control plane and every Pod, read
  1.122 GiB right after the 500-user release in step 9a and 1.079 GiB at the
  end. Those are the higher and the lower of two readings, not a measured
  peak: nothing sampled the node during cluster creation, the two Prometheus
  restarts or the drills.
- Prometheus was at 279 MiB resident right after that release and 252 MiB at
  the end. The head held 52,209 series before the release and 56,518 after.
- At the end, the Pods in the `p06-08-mon` namespace used 246 MiB, those in
  `p06-08-app` 24 MiB, and those in `p06-08-nodes` 10 MiB.

Lab-only settings. Do not copy these outside a lab:

- etcd runs with `--unsafe-no-fsync=true`, so it does not sync writes to disk.
- The control-plane metrics listen on `0.0.0.0`, so the scraper can reach
  them across the node.
- The scrape config sets `insecure_skip_verify` on the control-plane and
  kubelet jobs, which skips certificate checks on those scrapes.
- Every `for` is cut to 30 seconds in the copy the cluster loads. The
  rendered files keep the real values. The four most common are 39 rules at
  15m, 14 at 10m, 10 at 5m and 4 at 1h, and the other rules use other values.

Cleanup: the teardown deletes the kind cluster, and nothing reaches a cloud
account. The 16 MiB tmpfs used in drill 3 lives inside the node container, so
deleting the cluster removes it too. Drill 3 and drill 1 use `docker exec` on
the node container, so the script refuses a remote Docker engine (both
`DOCKER_HOST` and the Docker context are checked before the first Docker
call), and it refuses a kubectl context that does not start with `kind-`.

Eight runs went into this recording. Runs 1 to 3 and 5 ran on a GitHub-hosted
runner, and runs 4, 6, 7 and 8 on the lab host. Run 8 is the transcript. What
did not work the first time, each fixed in the script:

1. The first target table was empty, because the wait passed on an empty
   list. Drill 1 then "fired" for a scheduler that Prometheus had never
   discovered, so it passed for the wrong reason. The script now waits until
   every target is up, and the drill also queries `up` for the scheduler.
2. The volume Pod was OOM-killed with exit code 137 at a 16 MiB memory limit.
   Pages written to the tmpfs are charged to the writer's memory. The limit is
   now 64 MiB.
3. A `wget` to `localhost:8080` in the receiver Pod was refused. The receiver
   listens on IPv4, and the in-Pod calls now use `127.0.0.1`. The lab did not
   capture a cause beyond that observation.
4. A wait that matched the text `null` let the volume fill run before the
   kubelet had published volume stats. The wait now needs a number.
5. The sample-limit ticket did not fire in one run, because the release was
   rolled back before the alert had fired. The lab did not trace the exact
   cause, so the script now waits for the alert before the rollback.
6. Run 4 on the lab host stopped at cluster creation with no kind context.
   The output was filtered, so the cause was not captured. The script now keeps
   kind's log and prints its tail on failure. Run 6, on the same host, passed.
7. Run 7 printed `exit=141` in step 3a. The step piped `promtool` into `head`
   and read `${PIPESTATUS[0]}`, and `head` closed the pipe before `promtool`
   had finished writing. The step now keeps the output in a variable and reads
   `$?` straight after the command.
8. In runs 6 and 7 the reload check in step 10 printed `null` and then `1`,
   because a new Prometheus Pod has not scraped itself yet when the query
   runs, and the `topk(3)` query in step 9b broke a tie between series
   differently each time. The script now waits for the value 1 and asks for the
   top 2.

### Step 1: tools, pinned and checked

Each tool is a pinned release. The script checks its published SHA-256 before
it uses the file, and prints the result for each one.

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
promtool 3.16.0: sha256 68727009472a2c02... matches the pin and the published file
jsonnet 0.22.0: sha256 e87a93ea44e34da9... matches the pin and the published file
```

Check the versions on your workstation:

```bash
kind version; kubectl version --client | head -1; promtool --version | head -1 | cut -d' ' -f1-3; jsonnet --version
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
promtool, version 3.16.0
Jsonnet commandline interpreter (Go implementation) v0.22.0
```

### Step 2: render the mixins

The Kubernetes mixin is pinned at version-1.6.0, and the etcd mixin at
v3.7.4. The mixin is [kubernetes-sigs/kubernetes-mixin][km], and the etcd
mixin is in [etcd-io/etcd, under contrib/mixin][etcdmix]. The script clones
each at its tag, takes only the `contrib/mixin` directory of etcd, and stops
if either checkout is not the pinned commit:

```bash
git clone -q --depth 1 --branch version-1.6.0 https://github.com/kubernetes-sigs/kubernetes-mixin mixin
git clone -q --depth 1 --branch v3.7.4 --filter=blob:none --sparse https://github.com/etcd-io/etcd etcd
git -C etcd sparse-checkout set contrib/mixin
```

<!-- gate: output -->
```text
kubernetes-mixin version-1.6.0 at a819073e9cfa, etcd mixin v3.7.4 at 2e8a5c99e498: the commits match the pins
```

Then it renders the alerts and the recording rules. No jsonnet-bundler step is
needed, because they render without a vendor directory. The JSON copy of the
alerts is for the group table in step 2a. Run the commands from one empty
working directory, which holds the `mixin` and `etcd` checkouts and the files
the later steps write. Make the three directories the lab uses first:

```bash
mkdir -p render drill policies
(cd mixin && jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)' > ../render/kubernetes-alerts.yml
 jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusRules)' > ../render/kubernetes-rules.yml
 jsonnet -e '(import "mixin.libsonnet").prometheusAlerts' > ../render/kubernetes-alerts.json)
(cd etcd/contrib/mixin && jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)' > ../../../render/etcd-alerts.yml)
wc -l render/*.yml
```

<!-- gate: output -->
```text
  157 render/etcd-alerts.yml
  987 render/kubernetes-alerts.yml
  744 render/kubernetes-rules.yml
 1888 total
```

**Step 2a.** What each group covers. The severity decides the route: a
critical alert pages, and warning and info alerts open a ticket in this
lab. The table in "What each group covers" above is this output.

```bash
jq -r '.groups[] | [.name, (.rules|length), ([.rules[]|select(.labels.severity=="critical")]|length), ([.rules[]|select(.labels.severity=="warning")]|length), ([.rules[]|select(.labels.severity=="info")]|length)] | @tsv' render/kubernetes-alerts.json | column -t
```

<!-- gate: output -->
```text
kubernetes-apps                       17  0  17  0
kubernetes-resources                  8   0  5   3
kubernetes-storage                    5   3  2   0
kubernetes-system                     2   0  2   0
kube-apiserver-slos                   4   2  2   0
kubernetes-system-apiserver           7   2  5   0
kubernetes-system-kubelet             16  3  10  3
kubernetes-system-scheduler           2   1  1   0
kubernetes-system-controller-manager  2   1  1   0
kubernetes-system-kube-proxy          2   1  1   0
```

```bash
sed -n 1,10p render/kubernetes-alerts.yml
```

<!-- gate: output -->
```text
"groups":
- "name": "kubernetes-apps"
  "rules":
  - "alert": "KubePodCrashLooping"
    "annotations":
      "description": "Pod {{ $labels.namespace }}/{{ $labels.pod }} ({{ $labels.container }}) is in waiting state (reason: \"CrashLoopBackOff\")."
      "runbook_url": "https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubepodcrashlooping"
      "summary": "Pod is crash looping."
    "expr": |
      max_over_time(kube_pod_container_status_waiting_reason{reason="CrashLoopBackOff", job="kube-state-metrics"}[5m]) >= 1
```

The first alert in the file is KubePodCrashLooping. Its `expr` reads the
`kube_pod_container_status_waiting_reason` gauge from kube-state-metrics over
a five-minute window, which is why it resolves late in drill 2. Its
`runbook_url` points at the mixin's own `runbook.md`.

**Step 2b.** The mixin sets the API server SLO at 99 percent by default. This
step renders it again with a target of 99.9 percent, through a jsonnet merge
on `_config`, and greps the first 1h burn-rate threshold from both renders:

```bash
grep -m1 'burnrate1h) >' render/kubernetes-alerts.yml
(cd mixin && jsonnet -S -e 'std.manifestYamlDoc(((import "mixin.libsonnet") + { _config+:: { SLOs+: { apiserver+: { target: 0.999 } } } }).prometheusAlerts)' | grep -m1 'burnrate1h) >')
```

<!-- gate: output -->
```text
      sum by(cluster) (apiserver_request:burnrate1h) > (14.40 * 0.01000)
      sum by(cluster) (apiserver_request:burnrate1h) > (14.40 * 0.00100)
```

### Step 3: the platform rules, promtool check and unit tests

The mixins do not cover every rule this chapter needs. The lab writes the rest
by hand in `platform.rules.yml`, six rules in all, and tests them with
promtool. The file is not a Kubernetes object: Prometheus reads it as a plain
rule file. The table in "What the mixin leaves out" gives each rule's route.

```yaml
# platform.rules.yml
groups:
  - name: platform
    rules:
      - alert: Watchdog
        expr: vector(1)
        labels: {severity: none}
        annotations: {summary: "Always firing; if it stops reaching the receiver, the alert path is broken."}
      - alert: TargetDown
        expr: up == 0
        for: 5m
        labels: {severity: warning}
        annotations: {summary: A scrape target has been down for 5 minutes.}
      - alert: BlackboxProbeFailed
        expr: probe_success == 0
        for: 2m
        labels: {severity: critical}
        annotations: {summary: A probe from outside the workload fails.}
      - alert: NodeConntrackTableFilling
        expr: node_nf_conntrack_entries / node_nf_conntrack_entries_limit > 0.75
        for: 5m
        labels: {severity: warning}
        annotations: {summary: The conntrack table is over 75 percent full.}
      - alert: CoreDNSServfailRatioHigh
        expr: sum(rate(coredns_dns_responses_total{rcode="SERVFAIL"}[5m])) / sum(rate(coredns_dns_responses_total[5m])) > 0.05
        for: 10m
        labels: {severity: warning}
        annotations: {summary: More than 5 percent of DNS answers are SERVFAIL.}
      - alert: ScrapeSampleLimitHit
        expr: increase(prometheus_target_scrapes_exceeded_sample_limit_total[5m]) > 0
        for: 5m
        labels: {severity: warning}
        annotations: {summary: A scrape failed because it exceeded its sample_limit.}
```

`promtool check rules` reads the two rendered alert files and this one:

```bash
promtool check rules render/kubernetes-alerts.yml render/etcd-alerts.yml platform.rules.yml
```

<!-- gate: output -->
```text
Checking render/kubernetes-alerts.yml
  SUCCESS: 65 rules found

Checking render/etcd-alerts.yml
  SUCCESS: 15 rules found

Checking platform.rules.yml
  SUCCESS: 6 rules found
```

**Step 3a.** The mixin recording rules trip the duplicate-rules lint, and the
exit code stays 0. The script prints the first lines of the lint and then the
exit code of `promtool`, so a finding cannot hide behind a green exit, and it
repeats the check with the lint off. It keeps the output in a variable and
reads the exit code straight after, in `$?`. An earlier recording piped
`promtool` into `head` and read `${PIPESTATUS[0]}` instead: when `head`
closed the pipe early, `promtool` died of SIGPIPE and the line read
`exit=141`, which is not the exit code of the check. This step reads and
changes nothing.

```bash
lint=$(promtool check rules render/kubernetes-rules.yml 2>&1); rc=$?; echo "$lint" | head -6; echo "exit=$rc"
promtool check rules --lint=none render/kubernetes-rules.yml | tail -2
```

<!-- gate: output -->
```text
Checking render/kubernetes-rules.yml
  FAILED:
lint error 1 duplicate rule(s) found.
Metric: code_verb:apiserver_request_total:increase1h
Label(s):
Might cause inconsistency while recording expressions
exit=0
  SUCCESS: 72 rules found
```

**Step 3b.** The unit tests run on the workstation, before any cluster exists.
The [promtool reference][promtool] documents the command, and
[unit testing for rules][unittest] documents the file format. A test file
names the rule files, feeds `input_series` with a compact `values` notation
(`1x40` is the value 1 repeated, and `stale` is a stale marker), and states
under `alert_rule_test` which alerts must exist at an `eval_time`, with their
labels and annotations. An empty `exp_alerts` asserts that nothing fires.

```yaml
# platform.test.yaml
rule_files:
  - render/kubernetes-alerts.yml
  - render/etcd-alerts.yml
  - platform.rules.yml
evaluation_interval: 1m
tests:
  - name: Watchdog fires from the first evaluation
    alert_rule_test:
      - {eval_time: 1m, alertname: Watchdog, exp_alerts: [{exp_labels: {severity: none}, exp_annotations: {summary: "Always firing; if it stops reaching the receiver, the alert path is broken."}}]}
  - name: a crash loop opens a ticket after 15 minutes, not before
    interval: 1m
    input_series:
      - series: 'kube_pod_container_status_waiting_reason{job="kube-state-metrics",namespace="shop",pod="api-0",container="app",reason="CrashLoopBackOff"}'
        values: '1x40'
    alert_rule_test:
      - {eval_time: 10m, alertname: KubePodCrashLooping, exp_alerts: []}
      - eval_time: 20m
        alertname: KubePodCrashLooping
        exp_alerts:
          - exp_labels: {severity: warning, job: kube-state-metrics, namespace: shop, pod: api-0, container: app, reason: CrashLoopBackOff}
            exp_annotations:
              description: 'Pod shop/api-0 (app) is in waiting state (reason: "CrashLoopBackOff").'
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubepodcrashlooping
              summary: Pod is crash looping.
  - name: the scheduler target vanishing pages, a target that is only down does not
    interval: 1m
    input_series:
      - series: 'up{job="kube-scheduler",instance="10.0.0.5:10259"}'
        values: '1x10 stale'
      - series: 'up{job="kube-controller-manager",instance="10.0.0.5:10257"}'
        values: '1x10 0x30'
    alert_rule_test:
      - eval_time: 30m
        alertname: KubeSchedulerDown
        exp_alerts:
          - exp_labels: {severity: critical, job: kube-scheduler}
            exp_annotations:
              description: KubeScheduler has disappeared from Prometheus target discovery.
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubeschedulerdown
              summary: Target disappeared from Prometheus target discovery.
      - {eval_time: 30m, alertname: KubeControllerManagerDown, exp_alerts: []}
  - name: the API server burns its error budget fast
    interval: 1m
    input_series:
      - {series: 'apiserver_request:burnrate1h{cluster="c"}', values: '0.2x30'}
      - {series: 'apiserver_request:burnrate5m{cluster="c"}', values: '0.2x30'}
    alert_rule_test:
      - eval_time: 10m
        alertname: KubeAPIErrorBudgetBurn
        exp_alerts:
          - exp_labels: {severity: critical, long: 1h, short: 5m, cluster: c}
            exp_annotations:
              description: The Kube API server is burning too much error budget.
              runbook_url: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/master/runbook.md#alert-name-kubeapierrorbudgetburn
              summary: The Kube API server is burning too much error budget.
```

The four tests are the four cases the chapter leans on. Watchdog fires from
the first evaluation. A crash loop does not open a ticket at 10 minutes and
does at 20, because the mixin's `for` is 15 minutes. The scheduler series
going stale fires KubeSchedulerDown, while a controller manager whose `up` is
0 does not fire KubeControllerManagerDown: that is "Down is not absent" as a
test. And a 1h and 5m burn rate of 0.2 fires KubeAPIErrorBudgetBurn, which
the lab could not fire live (see "Cited, not run").

```bash
promtool test rules platform.test.yaml
```

<!-- gate: output -->
```text
Processing test file: platform.test.yaml
  SUCCESS

check: the four unit tests pass: ok
```

The last line comes from the script's own `check` helper, which runs the same
command again and prints `ok` or `FAILED`. A `FAILED` here would stop the
claim "four tests pass" from being true, so the script counts it.

**Step 3c (lab only).** The copy that the cluster loads has every `for` cut to
30 seconds, so a fault shows up within the lab's run time. The rendered
files keep their real values. The script counts the values before and after
the cut:

```bash
grep -h '"for"' render/kubernetes-alerts.yml render/etcd-alerts.yml | sort | uniq -c | sort -rn | head -4
for f in render/kubernetes-alerts.yml render/kubernetes-rules.yml render/etcd-alerts.yml platform.rules.yml; do
  sed -E 's/^( *)"for": ".*"$/\1"for": "30s"/; s/^( *)for: .*$/\1for: 30s/' "$f" > "drill/$(basename "$f")"
done
grep -h '"for"' drill/kubernetes-alerts.yml drill/etcd-alerts.yml | sort | uniq -c
promtool check rules --lint=none drill/*.yml | grep -c SUCCESS
```

<!-- gate: output -->
```text
     39     "for": "15m"
     14     "for": "10m"
     10     "for": "5m"
      4     "for": "1h"
     75     "for": "30s"
4
```

### Step 4: a cluster with reachable control-plane metrics

The script refuses to start if a kind cluster named `p06-08-alerts` already
exists, then creates the cluster from `kind.yaml`. The first patch, on the API
server, is the cluster-wide `restricted` default from
[Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): the script
copies `pod-security-admission.yaml` from the repository into a work
directory and mounts it, and `<work>` below stands for that directory. The
three patches after it are new. By default kubeadm binds the scheduler and
the controller manager to `127.0.0.1`, which a Pod cannot reach, and etcd
serves its metrics on `127.0.0.1:2381`. Each patch sets `extraArgs`, written
as `name` and `value` pairs as the [kubeadm control-plane flags
page][kubeadm] describes, so the metrics listen on all interfaces (`0.0.0.0`).
The etcd patch also sets `unsafe-no-fsync`, which the lab uses because its
host disk is slow and the cluster is disposable.

```yaml
# kind.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p06-08-alerts
nodes:
  - role: control-plane
    # kindest/node:v1.37.0
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <work>/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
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
        scheduler:
          extraArgs:
            - name: bind-address
              value: "0.0.0.0"
        controllerManager:
          extraArgs:
            - name: bind-address
              value: "0.0.0.0"
        etcd:
          local:
            extraArgs:
              # Lab cluster only: the disk is slow and the cluster is disposable.
              - name: unsafe-no-fsync
                value: "true"
              - name: listen-metrics-urls
                value: http://0.0.0.0:2381
```

The Kubernetes node image is v1.37.0, pinned by digest with its tag in a
comment. The script points `KUBECONFIG` at a file in its own work directory,
so your own kubeconfig is not touched, and it stops unless the new context
starts with `kind-`. The create command keeps kind's log in a file and prints
only two lines of it, or the last 15 lines if those two are missing:

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s >kind.log 2>&1; grep -E 'Creating cluster|Set kubectl context' kind.log || tail -15 kind.log
```

<!-- gate: output -->
```text
Creating cluster "p06-08-alerts" ...
Set kubectl context to "kind-p06-08-alerts"

kubectl context: kind-p06-08-alerts

the cluster was ready after 121 seconds
```

Next, check the node and the flags the static Pods were started with:

```bash
kubectl get nodes
kubectl -n kube-system get pods -l 'component in (kube-scheduler,kube-controller-manager,etcd)' -o json | jq -r '.items[] | .metadata.labels.component + ": " + (.spec.containers[0].command | map(select(test("bind-address|listen-metrics|no-fsync"))) | join(" "))'
```

<!-- gate: output -->
```text
NAME                          STATUS   ROLES           AGE   VERSION
p06-08-alerts-control-plane   Ready    control-plane   33s   v1.37.0
etcd: --unsafe-no-fsync=true --listen-metrics-urls=http://0.0.0.0:2381
kube-controller-manager: --bind-address=0.0.0.0
kube-scheduler: --bind-address=0.0.0.0
```

The `--unsafe-no-fsync=true` flag and the `0.0.0.0` bind addresses are
lab-only settings. Do not use them on a real control plane.

The rest of the lab uses a few values that the script keeps in variables. The
two addresses are the node container's address on the `kind` Docker network
and the cluster IP of the `kubernetes` Service. The NetworkPolicy in step 4b
needs both:

```bash
CLUSTER=p06-08-alerts
NODE=$CLUSTER-control-plane
MON=p06-08-mon APP=p06-08-app NODES=p06-08-nodes
# busybox:1.37.0
BUSYBOX=busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
NODE_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$NODE")
API_IP=$(kubectl get svc kubernetes -o jsonpath='{.spec.clusterIP}')
```

**Step 4a.** The namespaces are labelled before anything runs in them. The
application and the monitoring namespaces enforce, audit and warn at
`restricted`. The node-exporter namespace enforces `privileged`, with audit
and warn still at `restricted`, because node-exporter needs `hostNetwork` to
read the node's own conntrack table and network interfaces, and the baseline
level forbids `hostNetwork`. Nothing else runs in that namespace. The
exception is recorded in the registry of
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md),
with its reason, this chapter and an expiry of 2027-11-30. The script also
creates one ServiceAccount for each workload, so nothing runs as `default`.

```bash
kubectl create namespace p06-08-mon && kubectl label namespace p06-08-mon pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create namespace p06-08-app && kubectl label namespace p06-08-app pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create namespace p06-08-nodes && kubectl label namespace p06-08-nodes pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
for sa in prometheus alertmanager kube-state-metrics blackbox receiver; do kubectl -n $MON create serviceaccount $sa; done
kubectl -n $APP create serviceaccount catalog; kubectl -n $APP create serviceaccount crasher; kubectl -n $APP create serviceaccount volume
kubectl -n $NODES create serviceaccount node-exporter
```

Then the lab lists the three namespaces with their enforce level:

```bash
kubectl get namespaces -l 'pod-security.kubernetes.io/enforce in (restricted,privileged)' -L pod-security.kubernetes.io/enforce | grep p06-08
```

<!-- gate: output -->
```text
p06-08-app     Active   2s    restricted
p06-08-mon     Active   2s    restricted
p06-08-nodes   Active   1s    privileged
```

**Step 4b.** Default-deny goes into both the application and the monitoring
namespaces first. Explicit allows follow, one by one, as
[Part 02 ch.06](../02-networking/06-network-policies.md) teaches. In the
monitoring namespace the allow rule lets Pods talk to each other, to CoreDNS
(and its metrics port, 9153), to the node and API addresses on the listed
ports, and to the catalog on 8080. In the application namespace only
Prometheus and the blackbox exporter may reach the catalog, each by its own
policy. The two `/32` addresses below are examples: the script writes the
values of `NODE_IP` and `API_IP` there. Yours will differ.

```yaml
# netpol.yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: p06-08-mon }
spec: { podSelector: {}, policyTypes: [Ingress, Egress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-in-namespace-and-node, namespace: p06-08-mon }
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from: [{ podSelector: {} }]
  egress:
    - to: [{ podSelector: {} }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }, podSelector: { matchLabels: { k8s-app: kube-dns } } }]
      ports: [{ port: 53, protocol: UDP }, { port: 53, protocol: TCP }, { port: 9153, protocol: TCP }]
    - to: [{ ipBlock: { cidr: 172.18.0.2/32 } }, { ipBlock: { cidr: 10.96.0.1/32 } }]
      ports: [{ port: 443 }, { port: 6443 }, { port: 10250 }, { port: 10257 }, { port: 10259 }, { port: 2381 }, { port: 9100 }]
    - to: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: p06-08-app } } }]
      ports: [{ port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: default-deny, namespace: p06-08-app }
spec: { podSelector: {}, policyTypes: [Ingress, Egress] }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-prometheus, namespace: p06-08-app }
spec:
  podSelector: { matchLabels: { app: catalog } }
  policyTypes: [Ingress]
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: p06-08-mon } }, podSelector: { matchLabels: { app: prometheus } } }]
      ports: [{ port: 8080 }]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: allow-blackbox, namespace: p06-08-app }
spec:
  podSelector: { matchLabels: { app: catalog } }
  policyTypes: [Ingress]
  ingress:
    - from: [{ namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: p06-08-mon } }, podSelector: { matchLabels: { app: blackbox } } }]
      ports: [{ port: 8080 }]
```

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-in-namespace-and-node created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-prometheus created
networkpolicy.networking.k8s.io/allow-blackbox created
```

### Step 5: the stack without an operator

The stack is plain manifests. RBAC goes first, so the scrapers have their
permissions before anything runs. Prometheus may `get`, `list` and `watch`
nodes, `nodes/metrics`, services, endpoints and Pods, and may `get` the
non-resource URL `/metrics`, which is what the scheduler and the controller
manager check (step 6a). kube-state-metrics may only `list` and `watch` 14
kinds of object, and Secrets are not among them. See
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md) for why that matters.

```yaml
# rbac.yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: p06-08-prometheus }
rules:
  - { apiGroups: [""], resources: [nodes, nodes/metrics, services, endpoints, pods], verbs: [get, list, watch] }
  - { nonResourceURLs: [/metrics], verbs: [get] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: p06-08-prometheus }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p06-08-prometheus }
subjects: [{ kind: ServiceAccount, name: prometheus, namespace: p06-08-mon }]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: p06-08-kube-state-metrics }
rules:
  - { apiGroups: [""], resources: [namespaces, nodes, persistentvolumeclaims, persistentvolumes, pods, resourcequotas], verbs: [list, watch] }
  - { apiGroups: [apps], resources: [daemonsets, deployments, replicasets, statefulsets], verbs: [list, watch] }
  - { apiGroups: [batch], resources: [cronjobs, jobs], verbs: [list, watch] }
  - { apiGroups: [autoscaling], resources: [horizontalpodautoscalers], verbs: [list, watch] }
  - { apiGroups: [policy], resources: [poddisruptionbudgets], verbs: [list, watch] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: p06-08-kube-state-metrics }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p06-08-kube-state-metrics }
subjects: [{ kind: ServiceAccount, name: kube-state-metrics, namespace: p06-08-mon }]
```

```bash
kubectl apply -f rbac.yaml
```

<!-- gate: output -->
```text
clusterrole.rbac.authorization.k8s.io/p06-08-prometheus created
clusterrolebinding.rbac.authorization.k8s.io/p06-08-prometheus created
clusterrole.rbac.authorization.k8s.io/p06-08-kube-state-metrics created
clusterrolebinding.rbac.authorization.k8s.io/p06-08-kube-state-metrics created
```

**Step 5a.** The claim that kube-state-metrics cannot read Secrets is a
claim about the ClusterRole, so ask the API server. `kubectl auth can-i` with
`--as` asks as the account, and the answers are `yes` for Pods and `no` for
Secrets:

```bash
kubectl auth can-i list pods --all-namespaces --as=system:serviceaccount:$MON:kube-state-metrics
kubectl auth can-i list secrets --all-namespaces --as=system:serviceaccount:$MON:kube-state-metrics
```

<!-- gate: output -->
```text
yes
no
```

Four small files then go into ConfigMaps. The first is the webhook receiver,
a stand-in for a pager. It prints one line for each alert Alertmanager sends
it, with the route it arrived on, and it answers `GET /deadman?max=N` with
`ok` or `ALARM` from the age of the last Watchdog. That endpoint is the lab's
in-cluster dead man's switch.

```python
# receiver.py
import json, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
T0 = time.time(); last = {"watchdog": None}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        for a in body["alerts"]:
            l = a["labels"]
            print(f"t={time.time()-T0:5.0f}s route={self.path} {a['status']} severity={l.get('severity','-')} alert={l['alertname']}", flush=True)
            if l["alertname"] == "Watchdog": last["watchdog"] = time.time()
        self.send_response(200); self.end_headers()
    def do_GET(self):
        limit = float(self.path.split("max=")[-1]) if "max=" in self.path else 60.0
        age = None if last["watchdog"] is None else time.time() - last["watchdog"]
        word = "ok" if age is not None and age <= limit else "ALARM"
        self.send_response(200); self.end_headers()
        self.wfile.write(f"{word}: last Watchdog {'never' if age is None else '%.0fs ago' % age}, limit {limit:.0f}s\n".encode())
ThreadingHTTPServer(("", 8080), H).serve_forever()
```

The second is the stand-in catalog service. It serves `/healthz`, `/books`
and `/metrics`. With `USERS` unset it exports `bookstore_orders_total` (3
series) and `bookstore_http_requests_total` for 4 routes and 2 status codes
(8 series). With `USERS=500` it adds a `user_id` label to the request counter,
which is the bad release of Part B.

```python
# catalog.py
import json, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
USERS = int(os.environ.get("USERS", "0")); T0 = time.time()
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        if self.path == "/metrics":
            n = int(time.time() - T0)
            rows = ["# TYPE bookstore_http_requests_total counter", "# TYPE bookstore_orders_total counter"]
            for s in ("paid", "failed", "pending"): rows.append(f'bookstore_orders_total{{status="{s}"}} {n}')
            for r in ("/books", "/books/{id}", "/cart", "/orders"):
                for c in ("200", "500"):
                    if USERS: rows += [f'bookstore_http_requests_total{{route="{r}",code="{c}",user_id="u{u}"}} {n+u}' for u in range(USERS)]
                    else: rows.append(f'bookstore_http_requests_total{{route="{r}",code="{c}"}} {n}')
            body, ctype = "\n".join(rows) + "\n", "text/plain; version=0.0.4"
        elif self.path == "/healthz": body, ctype = "ok\n", "text/plain"
        else: body, ctype = json.dumps([{"id": 1, "title": "Dune"}]), "application/json"
        self.send_response(200); self.send_header("Content-Type", ctype); self.end_headers(); self.wfile.write(body.encode())
ThreadingHTTPServer(("", 8080), H).serve_forever()
```

The third is Alertmanager's configuration. Every alert goes to the `ticket`
receiver unless a route sends it elsewhere. Watchdog gets its own route with
no wait and a `repeat_interval` of 20 seconds. Alertmanager sends only on its
`group_interval` ticks (10 seconds here), and the receiver heard it every 30
seconds in the recording, often enough for the drill. Critical alerts go to
`page`. The inhibit rule mutes a warning while a critical alert with the same
`alertname`, `namespace` and `persistentvolumeclaim` is firing, which is why
drill 3 shows one record and not two. With `equal: [alertname]` alone, the
rule would also mute the warning for every other claim, so that form is for a
one-volume lab only.

```yaml
# alertmanager.yml
route:
  receiver: ticket
  group_by: [alertname, severity]
  group_wait: 5s
  group_interval: 10s
  repeat_interval: 1h
  routes:
    - matchers: ['alertname="Watchdog"']
      receiver: watchdog
      group_wait: 0s
      repeat_interval: 20s
    - matchers: ['severity="critical"']
      receiver: page
inhibit_rules:
  - source_matchers: ['severity="critical"']
    target_matchers: ['severity="warning"']
    equal: [alertname, namespace, persistentvolumeclaim]
receivers:
  - { name: page, webhook_configs: [{ url: "http://receiver:8080/page" }] }
  - { name: ticket, webhook_configs: [{ url: "http://receiver:8080/ticket" }] }
  - { name: watchdog, webhook_configs: [{ url: "http://receiver:8080/watchdog" }] }
```

The fourth is the blackbox exporter's two modules: an HTTP probe that wants a
2xx answer, and a DNS probe that asks for an A record of
`kubernetes.default.svc.cluster.local`.

```yaml
# blackbox.yml
modules:
  http_2xx: { prober: http, timeout: 5s, http: { preferred_ip_protocol: ip4 } }
  dns_kube:
    prober: dns
    timeout: 5s
    dns: { query_name: kubernetes.default.svc.cluster.local, query_type: A, preferred_ip_protocol: ip4, transport_protocol: udp }
```

Prometheus' own configuration is the longest file. The script builds it with
a shell function, `podjob`, because four jobs share one shape: they discover
Pods in `kube-system` and keep the one whose label matches, then rewrite the
address to the Pod IP and the component's metrics port. The scheduler and the
controller manager use HTTPS with the Prometheus ServiceAccount's token, and
skip certificate verification, which is lab-only: their certificates are
self-signed. etcd and CoreDNS use plain HTTP. The file below is what the
function writes, with its four expansions in place. The `bookstore` job is the
one that steps 10 and 11 change.

```yaml
# prometheus.yml
global: { scrape_interval: 15s, evaluation_interval: 15s }
alerting: { alertmanagers: [{ static_configs: [{ targets: ['alertmanager:9093'] }] }] }
rule_files: [/etc/prom-rules/kubernetes-alerts.yml, /etc/prom-rules/kubernetes-rules.yml, /etc/prom-rules/etcd-alerts.yml, /etc/prom-rules/platform.rules.yml]
scrape_configs:
  - job_name: prometheus
    static_configs: [{ targets: ['localhost:9090'] }]
  - job_name: alertmanager
    static_configs: [{ targets: ['alertmanager:9093'] }]
  - job_name: kube-state-metrics
    static_configs: [{ targets: ['kube-state-metrics:8080'] }]
  - job_name: kube-apiserver
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt, server_name: kubernetes }
    kubernetes_sd_configs: [{ role: endpoints, namespaces: { names: [default] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_service_name, __meta_kubernetes_endpoint_port_name], regex: kubernetes;https, action: keep }
  - job_name: kubelet
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }   # lab only: the kubelet certificate is self-signed
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
  - job_name: cadvisor
    metrics_path: /metrics/cadvisor
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
  - job_name: node-exporter
    kubernetes_sd_configs: [{ role: node }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_node_address_InternalIP], regex: (.+), replacement: '${1}:9100', target_label: __address__ }
      - { source_labels: [__meta_kubernetes_node_name], target_label: node }
  - job_name: kube-scheduler
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }   # lab only: the control-plane certificates are self-signed
    kubernetes_sd_configs: [{ role: pod, namespaces: { names: [kube-system] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_pod_label_component], regex: kube-scheduler, action: keep }
      - { source_labels: [__meta_kubernetes_pod_ip], replacement: '${1}:10259', target_label: __address__ }
  - job_name: kube-controller-manager
    scheme: https
    authorization: { credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token }
    tls_config: { insecure_skip_verify: true }   # lab only: the control-plane certificates are self-signed
    kubernetes_sd_configs: [{ role: pod, namespaces: { names: [kube-system] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_pod_label_component], regex: kube-controller-manager, action: keep }
      - { source_labels: [__meta_kubernetes_pod_ip], replacement: '${1}:10257', target_label: __address__ }
  - job_name: etcd
    scheme: http
    kubernetes_sd_configs: [{ role: pod, namespaces: { names: [kube-system] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_pod_label_component], regex: etcd, action: keep }
      - { source_labels: [__meta_kubernetes_pod_ip], replacement: '${1}:2381', target_label: __address__ }
  - job_name: coredns
    scheme: http
    kubernetes_sd_configs: [{ role: pod, namespaces: { names: [kube-system] } }]
    relabel_configs:
      - { source_labels: [__meta_kubernetes_pod_label_k8s_app], regex: kube-dns, action: keep }
      - { source_labels: [__meta_kubernetes_pod_ip], replacement: '${1}:9153', target_label: __address__ }
  - job_name: bookstore
    scrape_interval: 15s
    static_configs: [{ targets: ['catalog.p06-08-app.svc.cluster.local:8080'] }]
  - job_name: blackbox-http
    metrics_path: /probe
    params: { module: [http_2xx] }
    static_configs: [{ targets: ['http://catalog.p06-08-app.svc.cluster.local:8080/healthz'] }]
    relabel_configs: &probe
      - { source_labels: [__address__], target_label: __param_target }
      - { source_labels: [__param_target], target_label: instance }
      - { target_label: __address__, replacement: 'blackbox:9115' }
  - job_name: blackbox-dns
    metrics_path: /probe
    params: { module: [dns_kube] }
    static_configs: [{ targets: ['kube-dns.kube-system.svc.cluster.local:53'] }]
    relabel_configs: *probe
```

The script puts each file into a ConfigMap. The rules ConfigMap holds the
four rule files with every `for` already cut to 30 seconds (step 3c). The
Prometheus configuration is applied with `--dry-run=client` and `kubectl
apply`, so it can be replaced later in step 10 and step 11:

```bash
kubectl -n $MON create configmap receiver-script --from-file=receiver.py
kubectl -n $APP create configmap catalog-script --from-file=catalog.py
kubectl -n $MON create configmap alertmanager-config --from-file=alertmanager.yml
kubectl -n $MON create configmap blackbox-config --from-file=blackbox.yml
kubectl -n $MON create configmap prom-config --from-file=prometheus.yml --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $MON create configmap prom-rules --from-file=drill/kubernetes-alerts.yml --from-file=drill/kubernetes-rules.yml --from-file=drill/etcd-alerts.yml --from-file=drill/platform.rules.yml
```

The workloads come last. The script writes them to one file, `stack.yaml`,
in the three parts below, in this order, and applies it once. Each Pod carries
the baseline from [Part 01 ch.01](../01-core-workloads/01-pods.md#baseline).
A few settings differ from the plain baseline or from a default install, and
each has a reason. Prometheus and kube-state-metrics set
`automountServiceAccountToken: true`, because each authenticates to the API
with its own ServiceAccount's token and neither uses `default`. Alertmanager
runs with `--cluster.listen-address=` empty, so clustering is off for the
single replica. Prometheus runs without `--web.enable-lifecycle`, so no HTTP
endpoint can rewrite its configuration, and it keeps 6 hours of data. Its
data directory is an `emptyDir`, and the StatefulSet has no
`volumeClaimTemplates`. Every restart, including the two in steps 10 and 11,
starts the Pod with an empty TSDB, so the head count and memory at the end of
the run (step 13) describe a young head. In production, give Prometheus a
PersistentVolumeClaim.

Part 1 is the monitoring namespace, `p06-08-mon`:

```yaml
# stack.yaml, part 1 of 3: p06-08-mon
apiVersion: apps/v1
kind: Deployment
metadata: { name: receiver, namespace: p06-08-mon }
spec:
  replicas: 1
  selector: { matchLabels: { app: receiver } }
  template:
    metadata: { labels: { app: receiver } }
    spec:
      serviceAccountName: receiver
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: receiver
          # python:3.14-alpine
          image: python@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86
          args: ["python", "-u", "-B", "/app/receiver.py"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 64Mi } }
          volumeMounts: [{ name: app, mountPath: /app }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: app, configMap: { name: receiver-script } }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: receiver, namespace: p06-08-mon }
spec: { selector: { app: receiver }, ports: [{ port: 8080 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: alertmanager, namespace: p06-08-mon }
spec:
  replicas: 1
  selector: { matchLabels: { app: alertmanager } }
  template:
    metadata: { labels: { app: alertmanager } }
    spec:
      serviceAccountName: alertmanager
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: alertmanager
          # quay.io/prometheus/alertmanager:v0.35.1
          image: quay.io/prometheus/alertmanager@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09
          # One replica: clustering is switched off. Two or more replicas peer with --cluster.peer.
          args: ["--config.file=/etc/alertmanager/alertmanager.yml", "--storage.path=/alertmanager", "--cluster.listen-address="]
          ports: [{ containerPort: 9093 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { memory: 96Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/alertmanager }, { name: data, mountPath: /alertmanager }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: config, configMap: { name: alertmanager-config } }, { name: data, emptyDir: {} }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: alertmanager, namespace: p06-08-mon }
spec: { selector: { app: alertmanager }, ports: [{ port: 9093 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: kube-state-metrics, namespace: p06-08-mon }
spec:
  replicas: 1
  selector: { matchLabels: { app: kube-state-metrics } }
  template:
    metadata: { labels: { app: kube-state-metrics } }
    spec:
      serviceAccountName: kube-state-metrics
      automountServiceAccountToken: true   # dedicated ServiceAccount; it lists objects through the API
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: kube-state-metrics
          # registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.21.0
          image: registry.k8s.io/kube-state-metrics/kube-state-metrics@sha256:f087de8d12aa88c73469aaec9e72371c299bab95ee662144ba7a31ce848b0b47
          args: ["--resources=cronjobs,daemonsets,deployments,horizontalpodautoscalers,jobs,namespaces,nodes,persistentvolumeclaims,persistentvolumes,poddisruptionbudgets,pods,replicasets,resourcequotas,statefulsets"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 48Mi }, limits: { memory: 192Mi } }
---
apiVersion: v1
kind: Service
metadata: { name: kube-state-metrics, namespace: p06-08-mon }
spec: { selector: { app: kube-state-metrics }, ports: [{ port: 8080 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: blackbox, namespace: p06-08-mon }
spec:
  replicas: 1
  selector: { matchLabels: { app: blackbox } }
  template:
    metadata: { labels: { app: blackbox } }
    spec:
      serviceAccountName: blackbox
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: blackbox
          # quay.io/prometheus/blackbox-exporter:v0.30.0
          image: quay.io/prometheus/blackbox-exporter@sha256:d3ba6493692667093eba46635d7ab4ea31bc462825572990faac0bb824bdbd95
          args: ["--config.file=/etc/blackbox/blackbox.yml"]
          ports: [{ containerPort: 9115 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 64Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/blackbox }]
      volumes: [{ name: config, configMap: { name: blackbox-config } }]
---
apiVersion: v1
kind: Service
metadata: { name: blackbox, namespace: p06-08-mon }
spec: { selector: { app: blackbox }, ports: [{ port: 9115 }] }
---
apiVersion: apps/v1
kind: StatefulSet
metadata: { name: prometheus, namespace: p06-08-mon }
spec:
  serviceName: prometheus
  replicas: 1
  selector: { matchLabels: { app: prometheus } }
  template:
    metadata: { labels: { app: prometheus } }
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: true   # dedicated ServiceAccount; its token authenticates the scrapes
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: prometheus
          # quay.io/prometheus/prometheus:v3.16.0
          image: quay.io/prometheus/prometheus@sha256:9332054523223e2ddc18d8101799d54a4a8d823b030c53216f063a6c117773cd
          # No --web.enable-lifecycle: the config is reloaded with SIGHUP, so no HTTP endpoint can rewrite it.
          args: ["--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--storage.tsdb.retention.time=6h"]
          ports: [{ containerPort: 9090 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 100m, memory: 256Mi }, limits: { memory: 768Mi } }
          volumeMounts: [{ name: config, mountPath: /etc/prometheus }, { name: rules, mountPath: /etc/prom-rules }, { name: data, mountPath: /prometheus }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: config, configMap: { name: prom-config } }, { name: rules, configMap: { name: prom-rules } }, { name: data, emptyDir: {} }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: prometheus, namespace: p06-08-mon }
spec: { selector: { app: prometheus }, ports: [{ port: 9090 }] }
```

Part 2 is node-exporter alone, in the one privileged namespace. `hostNetwork:
true` is the field that namespace exists for. The Pod still runs as a
non-root user, drops every capability and has a read-only root filesystem, and
it mounts no hostPath volume.

```yaml
# stack.yaml, part 2 of 3: p06-08-nodes
apiVersion: apps/v1
kind: DaemonSet
metadata: { name: node-exporter, namespace: p06-08-nodes }
spec:
  selector: { matchLabels: { app: node-exporter } }
  template:
    metadata: { labels: { app: node-exporter } }
    spec:
      serviceAccountName: node-exporter
      automountServiceAccountToken: false
      hostNetwork: true   # the reason this namespace is privileged
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: node-exporter
          # quay.io/prometheus/node-exporter:v1.13.1
          image: quay.io/prometheus/node-exporter@sha256:011e2d12c5bff759b90804bda642664775d7b4b127bf5148539bb82d3f590bb7
          args: ["--web.listen-address=:9100"]
          ports: [{ containerPort: 9100 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 96Mi } }
```

Part 3 is the catalog, in the application namespace:

```yaml
# stack.yaml, part 3 of 3: p06-08-app
apiVersion: apps/v1
kind: Deployment
metadata: { name: catalog, namespace: p06-08-app }
spec:
  replicas: 1
  selector: { matchLabels: { app: catalog } }
  template:
    metadata: { labels: { app: catalog } }
    spec:
      serviceAccountName: catalog
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: catalog
          # python:3.14-alpine
          image: python@sha256:fc403c2c50f4565c87acd31ec1c134cd3bbd7819a35f3018307515d7ed1f6c86
          args: ["python", "-u", "-B", "/app/catalog.py"]
          ports: [{ containerPort: 8080 }]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 10m, memory: 24Mi }, limits: { memory: 96Mi } }
          volumeMounts: [{ name: app, mountPath: /app }, { name: tmp, mountPath: /tmp }]
      volumes: [{ name: app, configMap: { name: catalog-script } }, { name: tmp, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: catalog, namespace: p06-08-app }
spec: { selector: { app: catalog }, ports: [{ port: 8080 }] }
```

```bash
kubectl apply -f stack.yaml
```

<!-- gate: output -->
```text
deployment.apps/receiver created
service/receiver created
deployment.apps/alertmanager created
service/alertmanager created
deployment.apps/kube-state-metrics created
service/kube-state-metrics created
deployment.apps/blackbox created
service/blackbox created
statefulset.apps/prometheus created
service/prometheus created
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true)
daemonset.apps/node-exporter created
deployment.apps/catalog created
service/catalog created
```

The warning is for node-exporter, and it is expected. The DaemonSet uses host
networking, which the `restricted` level does not allow, and the namespace's
`warn` label is still `restricted`, so the API server says so. The apply goes
through because that namespace enforces `privileged`.

### Step 6: targets, rules, and three things that must be refused

Four small shell helpers send every query through the Prometheus Pod, so no
port is published on the host. `prom` calls one API path, `q` runs a PromQL
query and applies a `jq` filter to the result, `show_alerts` lists the alerts
Prometheus holds, and `rlog` greps the receiver's log:

```bash
prom() { kubectl -n $MON exec prometheus-0 -c prometheus -- wget -qO- "http://localhost:9090/api/v1/$1"; }
q() { prom "query?query=$(jq -rn --arg q "$1" '$q|@uri')" | jq -r "${2:-.data.result[]|[(.metric|del(.__name__)|tostring),.value[1]]|@tsv}"; }
show_alerts() { prom alerts | jq -r '.data.alerts[]|[.labels.alertname,.labels.severity,.state]|@tsv' | sort -u | column -t; }
rlog() { kubectl -n $MON logs deploy/receiver | grep -- "$1"; }
```

The first table lists each job, its targets and how many of them are up. The
script waits until every target is up before it prints this.

```bash
prom targets | jq -r '.data.activeTargets | group_by(.labels.job)[] | [.[0].labels.job, length, ([.[]|select(.health=="up")]|length)] | @tsv' | column -t
```

<!-- gate: output -->
```text
alertmanager             1  1
blackbox-dns             1  1
blackbox-http            1  1
bookstore                1  1
cadvisor                 1  1
coredns                  2  2
etcd                     1  1
kube-apiserver           1  1
kube-controller-manager  1  1
kube-scheduler           1  1
kube-state-metrics       1  1
kubelet                  1  1
node-exporter            1  1
prometheus               1  1
```

All 14 jobs are up. Next, the rules and the reload status:

```bash
prom rules | jq -r '.data.groups | [length, ([.[].rules[]|select(.type=="alerting")]|length), ([.[].rules[]|select(.type=="recording")]|length)] | "groups=\(.[0]) alerting=\(.[1]) recording=\(.[2])"'
prom status/config 2>/dev/null | jq -r '.status'
q 'prometheus_config_last_reload_successful' '.data.result[0].value[1]'
```

<!-- gate: output -->
```text
groups=28 alerting=86 recording=72
success
1
```

The rule count is 86 alerting and 72 recording rules in 28 groups. The
config reload succeeded.

Now three things that must be refused. Each one is a deliberate check.

**Step 6a (deliberate).** The scheduler and controller-manager metrics need a
bearer token. This request has none, so it is refused. The same request with
a short-lived token for the Prometheus ServiceAccount is allowed, because that
account's ClusterRole grants `get` on `/metrics` (step 5). Both requests run
inside the node container, which is where the node address is reachable:

```bash
TOKEN=$(kubectl -n $MON create token prometheus --duration=10m)
docker exec "$NODE" curl -sk -o /dev/null -w 'without a token: HTTP %{http_code}\n' "https://$NODE_IP:10259/metrics"
docker exec "$NODE" curl -sk -o /dev/null -w "with the prometheus token: HTTP %{http_code}\n" -H "Authorization: Bearer $TOKEN" "https://$NODE_IP:10259/metrics"
```

<!-- gate: output -->
```text
without a token: HTTP 403
with the prometheus token: HTTP 200
```

**Step 6b (deliberate).** A Pod outside the allow list calls Prometheus. The
Pod runs in `p06-08-app`, and the default-deny policy from step 4b stops it
there: that policy denies egress from the namespace, DNS included, so the
request times out. The timeout shows that default-deny is in force. It cannot
tell a blocked lookup from a closed ingress on the Prometheus side.

```bash
kubectl -n $APP run probe --rm -i --restart=Never --image=$BUSYBOX --overrides='{"spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"probe","image":"'"$BUSYBOX"'","command":["wget","-T","4","-qO-","http://prometheus.p06-08-mon.svc:9090/-/ready"],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}}]}}' 2>&1 | grep -E 'wget|^OK|Ready|ready|terminated'
```

<!-- gate: output -->
```text
wget: download timed out
pod p06-08-app/probe terminated (Error)
```

**Step 6c (deliberate).** The lifecycle API is off, so Prometheus refuses a
reload request over HTTP. A reload then needs a signal or a Pod restart. The
[configuration reference][promconf]
says an HTTP POST to `/-/reload` works only with `--web.enable-lifecycle`.

```bash
kubectl -n $MON exec prometheus-0 -c prometheus -- wget -qO- --post-data='' http://127.0.0.1:9090/-/reload
```

<!-- gate: output -->
```text
wget: server returned error: HTTP/1.1 403 Forbidden
command terminated with exit code 1
```

The lab runs without the lifecycle flag. To load a new ConfigMap, it restarts
the Pod.

### Step 7: the Watchdog reaches the receiver

The Watchdog is an alert that always fires. The receiver checks that it keeps
arriving. If it stops, the pipeline is broken somewhere between Prometheus,
Alertmanager and the webhook. The
[Watchdog runbook][watchdog]
explains the design.

The receiver's `/deadman` endpoint takes a `max` age in seconds. It answers
`ok` while the last Watchdog is younger than that.

```bash
rlog 'alert=Watchdog' | tail -3
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=60'
```

<!-- gate: output -->
```text
t=  165s route=/watchdog firing severity=none alert=Watchdog
t=  195s route=/watchdog firing severity=none alert=Watchdog
ok: last Watchdog 12s ago, limit 60s
```

The two log lines are 30 seconds apart, although the Watchdog route repeats at
20 seconds. Alertmanager sends only on its `group_interval` ticks, which the
lab sets to 10 seconds, and in this recording the repeat reached the receiver
every 30 seconds. The lab did not trace why it skipped the 20-second tick, so
use the observed 30 seconds when you set a limit. The check calls `127.0.0.1`,
not `localhost`, from inside the receiver Pod (see the third item in the list
of what did not work first time).

**Step 7a.** On a quiet one-node cluster, only two alerts fire with every `for`
at 30 seconds. `KubeProxyDown` fires because nothing scrapes kube-proxy in
this cluster, as "Down is not absent" explained. The Watchdog fires as it
should. The script waits 60 seconds before this step.

```bash
show_alerts
```

<!-- gate: output -->
```text
KubeProxyDown  critical  firing
Watchdog       none      firing
```

**Step 8.** The mixin records the API server SLO series. This query counts the
recorded series by name, then sums the 5 minute burn rate. The number after
each name is how many series carry it, and the final 0 is the burn rate of a
quiet cluster.

```bash
q 'count by (__name__) ({__name__=~"(apiserver_request|code_resource|cluster_verb|cluster_quantile).*:.*"})' '.data.result[]|[.metric.__name__,.value[1]]|@tsv' | column -t
q 'sum(apiserver_request:burnrate5m)' '.data.result[0].value[1]|tonumber|.*1000000|round/1000000'
```

<!-- gate: output -->
```text
cluster_quantile:scheduler_scheduling_algorithm_duration_seconds:histogram_quantile  3
cluster_quantile:apiserver_request_sli_duration_seconds:histogram_quantile           14
cluster_verb:apiserver_request_sli_bad_events:rate5m                                 2
cluster_verb:apiserver_request_sli_events:rate5m                                     2
apiserver_request:burnrate5m                                                         2
apiserver_request:burnrate1h                                                         2
apiserver_request:burnrate2h                                                         2
apiserver_request:burnrate30m                                                        2
apiserver_request:burnrate6h                                                         2
apiserver_request:burnrate1d                                                         2
apiserver_request:burnrate3d                                                         2
cluster_quantile:scheduler_scheduling_attempt_duration_seconds:histogram_quantile    3
cluster_quantile:scheduler_pod_scheduling_sli_duration_seconds:histogram_quantile    3
0
```

### Drill 1: stop the scheduler

This drill is deliberate. It removes the scheduler's static Pod manifest from
the node, so the kubelet stops the scheduler.

```bash
docker exec "$NODE" mv /etc/kubernetes/manifests/kube-scheduler.yaml /etc/kubernetes/kube-scheduler.yaml.off
```

The script waits until `KubeSchedulerDown` is firing, then reads three
things: whether the Pod exists, the `up` series of the scheduler job, and the
alert.

```bash
kubectl -n kube-system get pods -l component=kube-scheduler
q 'up{job="kube-scheduler"}'
show_alerts | grep -E 'KubeSchedulerDown'
```

<!-- gate: output -->
```text
No resources found in kube-system namespace.
KubeSchedulerDown  critical  firing
```

The Pod is gone, and the `up` query prints nothing: the series is absent, not
zero. That is the case `absent()` catches, and `KubeSchedulerDown` fires. Put
the manifest back, then read the receiver's log:

```bash
docker exec "$NODE" mv /etc/kubernetes/kube-scheduler.yaml.off /etc/kubernetes/manifests/kube-scheduler.yaml
rlog 'alert=KubeSchedulerDown'
```

<!-- gate: output -->
```text
t=  332s route=/page firing severity=critical alert=KubeSchedulerDown
t=  342s route=/page resolved severity=critical alert=KubeSchedulerDown
```

The alert reaches `/page` as critical, and it resolves 10 seconds later by
the receiver's clock, once the scheduler is back. The first run of this drill
passed for the wrong reason, as the list in the lab header says: Prometheus
had never discovered the scheduler, so the alert fired for a target that was
missing before the drill began. The query for `up` is what tells the two
cases apart.

### Drill 2: a crash-looping Pod

This drill is deliberate. The container exits with status 1, so the kubelet
restarts it and the Pod goes into `CrashLoopBackOff`.

```yaml
# crasher.yaml
apiVersion: apps/v1
kind: Deployment
metadata: { name: crasher, namespace: p06-08-app }
spec:
  replicas: 1
  selector: { matchLabels: { app: crasher } }
  template:
    metadata: { labels: { app: crasher } }
    spec:
      serviceAccountName: crasher
      automountServiceAccountToken: false
      securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
      containers:
        - name: app
          # busybox:1.37.0
          image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
          command: ["sh", "-c", "echo starting; sleep 2; exit 1"]
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
          resources: { requests: { cpu: 5m, memory: 8Mi }, limits: { memory: 16Mi } }
```

```bash
kubectl apply -f crasher.yaml
```

<!-- gate: output -->
```text
deployment.apps/crasher created
```

The script waits until the alert is firing and has reached the receiver, and
then reads the Pod and the log. The container sleeps 2 seconds and exits 1,
so the kubelet restarts it with a growing back-off:

```bash
kubectl -n $APP get pods -l app=crasher
rlog 'alert=KubePodCrashLooping'
```

<!-- gate: output -->
```text
NAME                       READY   STATUS   RESTARTS       AGE
crasher-7c75f58566-nmvqm   0/1     Error    5 (2m8s ago)   3m55s
t=  579s route=/ticket firing severity=warning alert=KubePodCrashLooping
```

The alert is a warning, so it opens a ticket on `/ticket` and does not page.
The rule's own `for` is 15 minutes, which the lab cuts to 30 seconds (step 3c).
Delete the crasher:

```bash
kubectl delete -f crasher.yaml
```

<!-- gate: output -->
```text
deployment.apps "crasher" deleted from p06-08-app namespace
```

The crash-loop alert looks back five minutes (`max_over_time` over `[5m]`),
so it stays firing for a while after the Pod is gone. Drill 3 runs in that
time, and the script comes back to drill 2 after drill 3.

### Drill 3: a volume that fills up

This drill is deliberate. It mounts a 16 MiB tmpfs inside the node
container, and binds it as a local PersistentVolume. Then it fills the volume
and checks which alerts reach the receiver. The tmpfs lives in the node
container, so the cluster teardown removes it. This is also why the script
guards against a remote Docker engine: `docker exec` has to reach the kind
node. The storage side of a full volume is in
[03.06](../03-config-and-storage/06-csi-snapshots-and-storage-failures.md).

```bash
docker exec "$NODE" sh -c 'mkdir -p /mnt/p06-08-vol && mount -t tmpfs -o size=16m tmpfs /mnt/p06-08-vol && chmod 777 /mnt/p06-08-vol && df -h /mnt/p06-08-vol | tail -1'
```

<!-- gate: output -->
```text
tmpfs            16M     0   16M   0% /mnt/p06-08-vol
```

The PersistentVolume is a `local` volume on that directory, pinned to the one
node. The claim names the volume, so no provisioner is involved. The Pod
writes to it. Its memory limit is 64 MiB, because the first version of the
Pod, at 16 MiB, was OOM-killed: pages written to a tmpfs are charged to the
writer's memory.

```yaml
# volume.yaml
apiVersion: v1
kind: PersistentVolume
metadata: { name: p06-08-vol }
spec:
  capacity: { storage: 16Mi }
  accessModes: [ReadWriteOnce]
  storageClassName: p06-08-local
  persistentVolumeReclaimPolicy: Retain
  local: { path: /mnt/p06-08-vol }
  nodeAffinity:
    required:
      nodeSelectorTerms: [{ matchExpressions: [{ key: kubernetes.io/hostname, operator: In, values: [p06-08-alerts-control-plane] }] }]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: data, namespace: p06-08-app }
spec: { accessModes: [ReadWriteOnce], storageClassName: p06-08-local, volumeName: p06-08-vol, resources: { requests: { storage: 16Mi } } }
---
apiVersion: v1
kind: Pod
metadata: { name: volume, namespace: p06-08-app, labels: { app: volume } }
spec:
  serviceAccountName: volume
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, fsGroup: 65534, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: app
      # busybox:1.37.0
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
      command: ["sleep", "3600"]
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
      resources: { requests: { cpu: 5m, memory: 8Mi }, limits: { memory: 64Mi } }   # written tmpfs pages are charged to the writer's memory cgroup
      volumeMounts: [{ name: data, mountPath: /data }]
  volumes: [{ name: data, persistentVolumeClaim: { claimName: data } }]
```

```bash
kubectl apply -f volume.yaml
```

<!-- gate: output -->
```text
persistentvolume/p06-08-vol created
persistentvolumeclaim/data created
pod/volume created
```

The script waits until the kubelet has published the volume's statistics, and
then asks for the available ratio. It returns 1, which means the volume is
empty:

```bash
q 'kubelet_volume_stats_available_bytes{persistentvolumeclaim="data"} / kubelet_volume_stats_capacity_bytes{persistentvolumeclaim="data"}' '.data.result[0].value[1]|tonumber|.*100|round/100'
```

<!-- gate: output -->
```text
1
```

**Fill it (deliberate).** Write until the volume is full:

```bash
kubectl -n $APP exec volume -- sh -c 'dd if=/dev/zero of=/data/fill bs=4k 2>&1 | tail -1; df -k /data | tail -1'
```

<!-- gate: output -->
```text
16777216 bytes (16.0MB) copied, 0.016939 seconds, 944.6MB/s
tmpfs                    16384     16384         0 100% /data
```

Now both fill alerts are firing: the critical one and the warning. Only the
critical one reaches the receiver, because the inhibit rule in
`alertmanager.yml` mutes the warning while the critical alert for the same
claim is active.

```bash
show_alerts | grep KubePersistentVolumeFillingUp
rlog 'alert=KubePersistentVolumeFillingUp'
```

<!-- gate: output -->
```text
KubePersistentVolumeFillingUp  critical  firing
KubePersistentVolumeFillingUp  warning   firing
t=  703s route=/page firing severity=critical alert=KubePersistentVolumeFillingUp
```

Free the space, and read the log again:

```bash
kubectl -n $APP exec volume -- rm /data/fill
rlog 'alert=KubePersistentVolumeFillingUp'
```

<!-- gate: output -->
```text
t=  703s route=/page firing severity=critical alert=KubePersistentVolumeFillingUp
t=  743s route=/page resolved severity=critical alert=KubePersistentVolumeFillingUp
```

**Drill 2, resolved.** Back to the crasher. The alert cleared about five
minutes after the delete, at 849 s on the receiver's clock:

```bash
rlog 'alert=KubePodCrashLooping'
```

<!-- gate: output -->
```text
t=  579s route=/ticket firing severity=warning alert=KubePodCrashLooping
t=  849s route=/ticket resolved severity=warning alert=KubePodCrashLooping
```

### Drill 4: the dead man's switch

This drill is deliberate. It stops Alertmanager, so the Watchdog stops
arriving at the receiver. The receiver notices the silence and raises an
ALARM once the last Watchdog is older than the limit. Then Alertmanager comes
back and the check passes again.

```bash
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
kubectl -n $MON scale deploy/alertmanager --replicas=0
```

<!-- gate: output -->
```text
ok: last Watchdog 26s ago, limit 45s
deployment.apps/alertmanager scaled
```

With Alertmanager still stopped, the check reports the silence:

```bash
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
kubectl -n $MON scale deploy/alertmanager --replicas=1
```

<!-- gate: output -->
```text
ALARM: last Watchdog 46s ago, limit 45s
deployment.apps/alertmanager scaled
```

```bash
kubectl -n $MON exec deploy/receiver -- wget -qO- 'http://127.0.0.1:8080/deadman?max=45'
```

<!-- gate: output -->
```text
ok: last Watchdog 3s ago, limit 45s
```

The receiver went from `ok` to `ALARM` once Alertmanager had been silent for
the 45-second limit, and back to `ok` as soon as it returned. That is the
logic of a dead man's switch working. It does not prove much about a real
outage, because this receiver runs in the same cluster as the pipeline it
watches. If the cluster, or its network, goes down, the check goes with it and
nobody is told. A real switch lives outside the cluster. The
[Watchdog runbook][watchdog] names PagerDuty's DeadMansSnitch as an example of
an external integration that alerts when the heartbeat stops.

### Part B: Prometheus under a bad release

Part A built the stack and checked that every target is up. Part B asks a
harder question: what happens to Prometheus when a release goes wrong? The
failure is a common one. A release adds a label with one value per user to a
request counter. Nothing errors, and the app works. The number of series that
Prometheus stores grows, and the memory use grows with it.

The app is the stand-in `catalog` from step 5, and the queries use the `q`
and `prom` helpers from step 6. Image digests and the baseline are in the
manifests there.

### Step 9: the budget, then the explosion

Before a release changes anything, record the budget. Three numbers tell you
how big the store is and how many samples each scrape brings in.

```bash
HEAD0=$(q 'prometheus_tsdb_head_series' '.data.result[0].value[1]')
q 'count({job="bookstore"})' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
echo "head series: $HEAD0"
```

<!-- gate: output -->
```
16
11
head series: 52209
```

The `count` is 16 series for the `bookstore` job. The scrape brings in 11
samples. The head block holds 52,209 series in total, across every job. The
head block is the in-memory part of the TSDB, which is where new samples land
before they are written to disk in two-hour blocks.

**Step 9a (deliberate).** Now the release. It sets `USERS` to 500, so the
counter gains a `user_id` label with 500 values:

```bash
kubectl -n $APP set env deploy/catalog USERS=500
kubectl -n $APP rollout status deploy/catalog --timeout=120s
```

<!-- gate: output -->
```
deployment.apps/catalog env updated
Waiting for deployment "catalog" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "catalog" rollout to finish: 1 old replicas are pending termination...
deployment "catalog" successfully rolled out
```

Check the same numbers again, and the memory use of the store and the node:

```bash
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
echo "head series: $(q 'prometheus_tsdb_head_series' '.data.result[0].value[1]'), was $HEAD0"
q 'process_resident_memory_bytes{job="prometheus"} / 1024 / 1024' '.data.result[0].value[1]|tonumber|round'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
```

<!-- gate: output -->
```
4003
head series: 56518, was 52209
279
p06-08-alerts-control-plane 1.122GiB / 7.134GiB
```

One scrape now brings in 4003 samples, up from 11. The head block grew by
4,309 series to 56,518. About 4,000 of them are the counter's new series
(the 8 old ones were already in the 52,209 and stay in the head until it is
garbage collected), and the rest came with the rollout, such
as the new Pod's own cAdvisor and kube-state series. Prometheus holds 279 MiB
resident. The `docker stats` line is the kind node container, which runs the
control plane and every Pod in the cluster. Its 1.122 GiB is one reading, not
a peak, because the lab takes only two. The limit shown, 7.134 GiB, is the
memory the lab host has. It is not a limit set on the node.

**Step 9b: find the series.**

A series count does not say which label is at fault. The TSDB status endpoint
answers both questions: which metrics hold the most series, and which labels
have the most distinct values. The third query counts series by metric name,
for the bookstore job only, and keeps the top two.

```bash
prom 'status/tsdb?limit=3' | jq -c '.data.seriesCountByMetricName'
prom 'status/tsdb?limit=3' | jq -c '.data.labelValueCountByLabelName'
q 'topk(2, count by (__name__) ({job="bookstore"}))' '.data.result[]|[.metric.__name__,.value[1]]|@tsv'
```

<!-- gate: output -->
```
[{"name":"etcd_request_duration_seconds_bucket","value":5016},{"name":"apiserver_request_duration_seconds_bucket","value":4368},{"name":"bookstore_http_requests_total","value":4008}]
[{"name":"__name__","value":1782},{"name":"user_id","value":500},{"name":"name","value":470}]
bookstore_http_requests_total   4000
bookstore_orders_total  3
```

The label with 500 values is `user_id`: it is second in the list, behind
`__name__` itself. The metric with the most series from the `bookstore` job is
`bookstore_http_requests_total`, with 4000. The endpoint reports 4008 for the
same metric. The gap of 8 matches the 4 routes times 2 status codes the
counter had before the release, which the head may still hold. The lab did not
check that this is the whole reason. Both numbers point at the same counter.
The endpoint and its `limit` parameter are described in the
[Prometheus HTTP API][prom-api].

### Step 10: a relabel drop, while the app is fixed

The app is the real fix, and it takes a release to ship. Until then,
Prometheus can drop the one series that causes the damage. A
`metric_relabel_configs` rule runs after the scrape and before the samples are
stored. This rule drops any sample of `bookstore_http_requests_total` that has
a `user_id` label:

```yaml
# fragment: the rule in the bookstore scrape job, no kind
metric_relabel_configs:
  - source_labels: [__name__, user_id]
    regex: bookstore_http_requests_total;.+
    action: drop
```

The script rebuilds `prometheus.yml` with this rule in the `bookstore` job
and applies the ConfigMap again with the same `kubectl create configmap ...
--dry-run=client -o yaml | kubectl apply -f -` command as in step 5. The rule
takes effect when Prometheus reads its configuration. A running Pod would
wait for the kubelet's next sync of the ConfigMap volume, and Prometheus
does not watch the file, so the lab restarts the StatefulSet: a new Pod reads
the changed ConfigMap at once. The lifecycle API is off, so there is no HTTP
reload (step 6c). Prometheus also reloads its configuration on `SIGHUP`, as
the [configuration reference][prom-config] describes.

```bash
kubectl -n $MON rollout restart statefulset/prometheus && kubectl -n $MON rollout status statefulset/prometheus --timeout=180s
```

<!-- gate: output -->
```
statefulset.apps/prometheus restarted
Waiting for partitioned roll out to finish: 0 out of 1 new pods have been updated...
Waiting for 1 pods to be ready...
Waiting for 1 pods to be ready...
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

Check the four numbers that matter:

```bash
q 'prometheus_config_last_reload_successful' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_post_metric_relabeling{job="bookstore"}' '.data.result[0].value[1]'
q 'count({job="bookstore"})' '.data.result[0].value[1]'
```

<!-- gate: output -->
```
1
4003
3
8
```

The first query returns 1: the configuration the new Pod loaded is valid.
The script waits for that value, because a new Pod has not yet scraped itself
for a moment after it starts, and the query returns nothing until it has. The
numbers after it show the drop: the scrape still sees 4003 samples,
because the drop happens after the scrape, and 3 are left after relabeling.
The job has 8 series where it had 16 before the release: the 3 order counters
and the 5 series Prometheus adds for every scrape (`up` and four `scrape_*`
series). The series for every other metric are kept. The per-user series of
this one metric are gone, and that is the trade. The app team still needs to
remove the label.

### Step 11: sample_limit as the hard stop

This step is deliberate. The 500-user release is still running, and the
relabel rule is removed to show what happens when only a limit guards the
store. `sample_limit` is set on the scrape job. When a target exposes more
samples than the limit after metric relabeling, Prometheus fails the whole
scrape and keeps none of its samples:

```yaml
# fragment: the bookstore scrape job, with the relabel rule removed, no kind
sample_limit: 500
```

The script applies the ConfigMap with this setting in place of the relabel
rule, and restarts the StatefulSet the same way as before:

```bash
kubectl -n $MON rollout restart statefulset/prometheus && kubectl -n $MON rollout status statefulset/prometheus --timeout=180s
```

<!-- gate: output -->
```
statefulset.apps/prometheus restarted
Waiting for partitioned roll out to finish: 0 out of 1 new pods have been updated...
Waiting for 1 pods to be ready...
Waiting for 1 pods to be ready...
Waiting for 1 pods to be ready...
partitioned roll out complete: 1 new pods have been updated...
```

Read the target's state:

```bash
q 'up{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_post_metric_relabeling{job="bookstore"}' '.data.result[0].value[1]'
prom targets | jq -r '.data.activeTargets[]|select(.labels.job=="bookstore")|"lastError: "+.lastError'
```

<!-- gate: output -->
```
0
4003
4003
lastError: sample limit exceeded
```

```bash
q 'prometheus_target_scrapes_exceeded_sample_limit_total' '.data.result[0].value[1]|tonumber>0'
```

<!-- gate: output -->
```
true
```

The limit held. The job is down, `up` is 0, and the scrape kept none of its
4003 samples. The count of scrapes that hit the limit is above zero.

**Step 11a.** The platform rule that watches for this opens a ticket. The rule
is `ScrapeSampleLimitHit`, and it is a warning that goes to the ticket route,
not the pager. The rule uses `increase()`, which needs two samples of the
counter in its window with a rise between them, so the alert comes a little
after the first failure.

```bash
rlog 'alert=ScrapeSampleLimitHit'
```

<!-- gate: output -->
```
t= 1040s route=/ticket firing severity=warning alert=ScrapeSampleLimitHit
```

**Step 11b.** Only the `bookstore` job is down. Every other target is up.

```bash
q 'up == 0' '.data.result[]|.metric.job'
```

<!-- gate: output -->
```
bookstore
```

**Step 11c.** Roll the release back. The scrape recovers, and the limit stays
in place.

```bash
kubectl -n $APP set env deploy/catalog USERS-
kubectl -n $APP rollout status deploy/catalog --timeout=120s
```

<!-- gate: output -->
```
deployment.apps/catalog env updated
Waiting for deployment "catalog" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "catalog" rollout to finish: 1 old replicas are pending termination...
deployment "catalog" successfully rolled out
```

```bash
q 'up{job="bookstore"}' '.data.result[0].value[1]'
q 'scrape_samples_scraped{job="bookstore"}' '.data.result[0].value[1]'
```

<!-- gate: output -->
```
1
11
```

The trade is this. The relabel rule kept the job up and lost one metric's
per-user series. The `sample_limit` keeps the store bounded, and in exchange
it drops every sample of the whole job while the limit is hit. A job with no
data is a louder failure than a lost label, and that loudness is the point.
The `up == 0` query and the `ScrapeSampleLimitHit` rule are what show the gap.
Use the relabel rule as the first response, and keep the limit as the hard
stop for a release that gets past review.

### Step 12: a probe that fails for a broken route

Metrics from inside the workload cannot tell you whether a route works from
outside it. A blackbox exporter can. It probes a URL or a DNS name, and it
reports `probe_success` as 1 or 0. The exporter takes the target as a
`target` parameter on `/probe`, and the scrape config rewrites each address to
the exporter ([README][blackbox]), as the two probe jobs in step 5 do. A
NetworkPolicy from
[Part 02 ch.06](../02-networking/06-network-policies.md) decides whether the
probe reaches the catalog.

First, the healthy state:

```bash
q 'probe_success' '.data.result[]|[.metric.job,.metric.instance,.value[1]]|@tsv' | column -t
```

<!-- gate: output -->
```
blackbox-http  http://catalog.p06-08-app.svc.cluster.local:8080/healthz  1
blackbox-dns   kube-dns.kube-system.svc.cluster.local:53                 1
```

Both probes succeed. The HTTP probe reaches the catalog's `/healthz`. The DNS
probe asks the cluster DNS for a name.

**Step 12a (deliberate).** Delete the policy `allow-blackbox`, which lets the
probe reach the catalog. Then watch what the platform sees:

```bash
kubectl -n $APP delete networkpolicy allow-blackbox
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "allow-blackbox" deleted from p06-08-app namespace
```

The script waits until `BlackboxProbeFailed` is firing and has reached the
receiver, then reads the probe, the HTTP status the probe saw, the app's own
`up`, and the log:

```bash
q 'probe_success{job="blackbox-http"}' '.data.result[0].value[1]'
q 'probe_http_status_code{job="blackbox-http"}' '.data.result[0].value[1]'
q 'up{job="bookstore"}' '.data.result[0].value[1]'
rlog 'alert=BlackboxProbeFailed'
```

<!-- gate: output -->
```
0
0
1
t= 1100s route=/page firing severity=critical alert=BlackboxProbeFailed
```

The probe fails: `probe_success` is 0, and the HTTP status code is 0. The
`bookstore` job still reports `up` 1, so the in-cluster scrape is healthy
while the outside route is not. That gap is the reason to probe from outside.
The alert `BlackboxProbeFailed` pages on the `/page` route with severity
`critical`.

Restore the policy, then check that the alert resolves:

```bash
kubectl apply -f netpol.yaml 2>&1 | grep -E 'allow-blackbox |created'
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/allow-blackbox created
```

```bash
rlog 'alert=BlackboxProbeFailed'
```

<!-- gate: output -->
```
t= 1100s route=/page firing severity=critical alert=BlackboxProbeFailed
t= 1110s route=/page resolved severity=critical alert=BlackboxProbeFailed
```

The alert resolved 10 seconds after the policy came back, by the times the log
prints. The policy manifest is the `allow-blackbox` document from step 4b.
The [network policy chapter](../02-networking/06-network-policies.md) covers
the default-deny pattern that an allow policy like this one sits on.

**Step 12b.** The DNS probe answers a different question, and CoreDNS and the
node can explain the answer. The queries below read the DNS probe, the CoreDNS
response counts, the 99th percentile of CoreDNS request duration, and the
node's conntrack table. CoreDNS exposes its counters on `/metrics`, as the
[CoreDNS metrics plugin](https://coredns.io/plugins/metrics/) documents. The
conntrack counters come from node_exporter, whose conntrack collector is on by
default on Linux ([README][node-exp]). The DNS side of the cluster is covered
in [Part 02, ch. 03](../02-networking/03-dns-and-discovery.md).

```bash
q 'probe_success{job="blackbox-dns"}' '.data.result[0].value[1]'
q 'probe_dns_lookup_time_seconds{job="blackbox-dns"}' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
q 'sum by (rcode) (increase(coredns_dns_responses_total[10m]))' '.data.result[]|[.metric.rcode,(.value[1]|tonumber|round)]|@tsv'
q 'sum(rate(coredns_dns_requests_total[10m]))' '.data.result[0].value[1]|tonumber|.*100|round/100'
q 'histogram_quantile(0.99, sum by (le) (rate(coredns_dns_request_duration_seconds_bucket[10m])))' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
q 'node_nf_conntrack_entries' '.data.result[0].value[1]'
q 'node_nf_conntrack_entries / node_nf_conntrack_entries_limit' '.data.result[0].value[1]|tonumber|.*10000|round/10000'
```

<!-- gate: output -->
```
1
0.0038
NOERROR 94
NXDOMAIN    169
SERVFAIL    0
0.44
0.0009
717
0.0055
```

The DNS probe succeeds, and the lookup took 0.0038 seconds. The queries
use a 10-minute window, but Prometheus had restarted about three minutes
earlier (step 11), so the window holds only that data. In that time CoreDNS
answered 94 queries with NOERROR, 169 with NXDOMAIN, and none with SERVFAIL. The lab does not break down which names drew the NXDOMAIN
answers, so do not read more into that split than the numbers show. The
0.44 in the output is a lower bound on the request rate, because `rate()`
divides by the full 10 minutes even though the data covers about three. The
99th percentile of request duration, 0.0009 seconds, is likewise computed over
that short span. Both figures come from this one run on a single kind node.
Treat them as measurements from this lab, not as targets. The conntrack table
holds 717 entries, 0.0055 of its limit.

### Step 13: the footprint

This step measures what the whole part cost in memory. The first query sums
the working set of each namespace the lab created. The working set is the
memory a container holds that it has not given back. The rest are the
Prometheus numbers and the node, and the last file is the host's memory
pressure.

```bash
q 'sum by (namespace) (container_memory_working_set_bytes{job="cadvisor",namespace=~"p06-08-.*",container!=""}) / 1024 / 1024' '.data.result[]|[.metric.namespace,(.value[1]|tonumber|round)]|@tsv' | column -t
q 'process_resident_memory_bytes{job="prometheus"} / 1024 / 1024' '.data.result[0].value[1]|tonumber|round'
q 'prometheus_tsdb_head_series' '.data.result[0].value[1]'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$NODE"
cat /proc/pressure/memory
```

<!-- gate: output -->
```
p06-08-mon    246
p06-08-app    24
p06-08-nodes  10
252
52689
p06-08-alerts-control-plane 1.079GiB / 7.134GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=1402973278
full avg10=0.00 avg60=0.00 avg300=0.00 total=960909421
```

At the end, the monitoring namespace holds 246 MiB of working set, and
Prometheus holds 252 MiB resident. The head block is at 52,689 series, against
56,518 after the release. Do not read that as the head shrinking after the
rollback. The data directory is an `emptyDir`, so the restarts in steps 10 and
11 each started Prometheus with an empty TSDB, and this is a young head with
the same targets. The node container read 1.079 GiB, against 1.122 GiB after
the release: two readings, not a peak and a trough. The
`/proc/pressure/memory` file is host-wide, so other work on the lab host can
raise it. Here it read 0.00 at the 5-minute average.

The lab ran on a single host with 4 vCPU and about 7 GiB of memory, under
Ubuntu 26.04.1 LTS and Docker 29.8.2, as the recording header states. The
numbers belong to that host. Your host will differ, so measure the same
queries on your own cluster before you size anything from them.

### Step 14: teardown

Delete the kind cluster. The teardown line comes first. The second line is the
whole lab's runtime as the recording reports it.

```bash
kind delete cluster --name "$CLUSTER" 2>&1 | tail -1
```

<!-- gate: output -->
```
Deleted nodes: ["p06-08-alerts-control-plane"]
```

<!-- gate: output -->
```
the lab took 1337 seconds after the cluster was requested; failed checks: 0
```

The lab took 1337 seconds, about 22 minutes, from the moment the cluster was
requested. The cluster itself was ready after 121 seconds. The run reports zero
failed checks, and the kind cluster is deleted. The one `check` in the script
is the unit-test run in step 3b.

## Cited, not run

Each item below was named in this chapter and not run in the lab. Each gives
the source to read and the reason it stayed out of the run. None is a lab
result.

- **The HA Prometheus pair and its deduplication.** Not built here. It is
  [13.09, sections 8a to 8h][r-1309]: link only.
- **Thanos (sidecar and receive), Mimir and VictoriaMetrics cluster.** Not
  run. [13.09, Which long-term store][r-1309-store] already has the sourced
  table. Sources: the [Thanos design][thanos], the [Mimir documentation][mimir]
  and the [VictoriaMetrics cluster documentation][vmcluster].
- **Alertmanager clustering with two replicas.** The lab runs one replica with
  `--cluster.listen-address=` empty. Source: the
  [Alertmanager README][am-ha], which describes gossip on port 9094 over TCP
  and UDP, `--cluster.peer`, and Prometheus sending to every Alertmanager and
  not through a load balancer.
- **A dead man's switch outside the cluster.** The lab's `/deadman` endpoint
  is an in-cluster stand-in. Source: the [Watchdog runbook][watchdog], with
  PagerDuty's DeadMansSnitch as its example.
- **The Probe and PrometheusRule resources and the Prometheus Operator.** The
  lab runs no operator, and [06.01][c01] installs it. The `helm template`
  route to the same rules is named, not run. Source: the
  [kubernetes-mixin README][mixin-readme].
- **`KubeAPIErrorBudgetBurn` firing live.** Proved only by the promtool unit
  test in step 3b. `apiserver_request:availability30d` is empty on a fresh
  Prometheus because it needs 30 days of history. Source: the mixin's
  [config.libsonnet][cfg-lib] (`SLOs.apiserver`), and [06.07][c07] for the
  method.
- **An etcd alert firing (`etcdNoLeader`, `etcdInsufficientMembers`).** The
  rules load and evaluate, but stopping the only etcd takes the API server
  down. The quorum drills are in [11.08][c11-08], on three etcd containers.
  Source: the [etcd mixin][etcd-mixin].
- **The other critical mixin alerts.** KubeAPIDown, KubeletDown,
  KubeControllerManagerDown, the three certificate-expiration criticals,
  KubePersistentVolumeInodesFillingUp and KubePersistentVolumeErrors were
  loaded and never fired. KubeControllerManagerDown is covered only by the
  step 3b unit test. Source: the mixin's [alerts directory][mixin-alerts] at
  the pinned tag.
- **The node-mixin and the prometheus-mixin.** The lab loads neither.
  NodeConntrackTableFilling and ScrapeSampleLimitHit are teaching copies of
  the node-mixin's NodeHighNumberConntrackEntriesUsed and the
  prometheus-mixin's PrometheusScrapeSampleLimitHit, and production should
  adopt the upstream ones. Sources: the [node-mixin][node-mixin] at
  node_exporter v1.13.1 and the [prometheus-mixin][prom-mixin] at Prometheus
  v3.16.0.
- **`NodeConntrackTableFilling` and `CoreDNSServfailRatioHigh` firing.** Both
  rules were loaded and queried (conntrack ratio 0.0055, SERVFAIL 0) and never
  tripped. Sources: the [node_exporter README][ne-enabled] and the
  [CoreDNS metrics plugin][coredns-metrics].
- **kube-proxy metrics and sync time.** Nothing scrapes kube-proxy in the
  lab, which is why `KubeProxyDown` fires on the quiet cluster. Source:
  [Kubernetes system metrics][k8s-metrics].
- **The mixin's Grafana dashboards.** They need grafonnet through
  jsonnet-bundler, and Grafana. Out of scope here. Source: the
  [kubernetes-mixin README][mixin-readme].
- **node-exporter filesystem alerts with read-only host mounts.** The lab
  gives node-exporter `hostNetwork` and nothing else. Source: the
  [node_exporter README, Docker section][ne-docker].
- **Scraping the control plane over verified TLS.** The lab uses
  `insecure_skip_verify`, named as lab-only. [06.04][c04], step 0, shows
  `serverTLSBootstrap`. Source: the control-plane ports in
  [Ports and protocols][ports].

## How it works under the hood

Five behaviours explain most of what the lab showed.

**`absent()` and staleness.** A target that leaves discovery does not keep its
last value. Its series go stale, and queries stop returning them. `absent(v)`
returns one element with the value 1 when nothing matches
([absent][absent]). That is why KubeSchedulerDown is an `absent()` rule: it
fires when the target is missing, not when it is merely down. Drill 1 shows
the first case, with the empty `up` query, and the unit test in step 3b
shows both cases side by side: a scheduler series that goes stale fires the
alert, and a controller manager with `up` at 0 does not.

**`increase()` needs two samples.** `increase()` measures how a counter moved
over a window. With one sample in the window, or two samples with no rise
between them, there is nothing to measure. `ScrapeSampleLimitHit` is built on
it (step 11a). In the run where the ticket did not fire, the rollback came
before the alert had fired. The lab did not trace the exact cause, so the
script now waits for the alert before it rolls back.

**`sample_limit` counts after metric relabeling.** Prometheus compares the
limit with the samples left after `metric_relabel_configs`. Above the limit
the whole scrape fails, and `up` is 0 even though the target answered. In
step 11 the relabel rule was removed, so `scrape_samples_scraped` and
`scrape_samples_post_metric_relabeling` were both 4003. In step 10, with the
rule in place, the second was 3, far under the limit of 500. That is
why the post-relabel count is the one that matters, and why a relabel drop
that works also avoids the limit.

**`max_over_time` makes the crash-loop alert resolve late.** The mixin's
`KubePodCrashLooping` expression takes `max_over_time` of the
`kube_pod_container_status_waiting_reason` gauge for `CrashLoopBackOff` over
`[5m]`. A sample from five minutes ago still counts, so the alert stays firing
for about five minutes after the Pod is gone. In the transcript it fired at
579 s and resolved at 849 s. It is working as written.

**The dead man's switch is an age against a limit.** The Watchdog always
fires, and in the lab it reached the receiver every 30 seconds: the route
repeats at 20 seconds, but Alertmanager sends only on its 10-second
`group_interval` ticks. The limit must exceed that real cadence, and 45
seconds is more than 30. `receiver.py`
stores the time of the last Watchdog it saw, and `/deadman?max=N` answers
`ok` while that age is at most N seconds and `ALARM` after. With Alertmanager
scaled to zero, the age grew until it passed the 45-second limit, and it
dropped back to 0 seconds once Alertmanager returned. The same check run by a
service outside the cluster is the production design.

## Production notes

The lab is one kind cluster on one host. Each note below is a place where a
real cluster differs.

> **In production:** keep the `for` values real. Step 3c cut every `for` to 30
> seconds so alerts fire in minutes. That copy is for the lab only.

> **In production:** scrape over TLS with a CA, and serve kubelet certificates
> with `serverTLSBootstrap` ([06.04][c04], step 0). Do not use
> `insecure_skip_verify` to make a scrape work.

> **In production:** bind metrics to the node's address, not `0.0.0.0`, and
> restrict the port with a host firewall. The scheduler's `/metrics` returned
> 403 with no token and 200 with the Prometheus ServiceAccount's token. A
> token protects the data, but an open bind still answers on every network the
> node has. The lab's egress allow list only limits which Pods may call those
> ports.

> **In production:** every hand-written alert needs a `runbook_url`. The
> mixin's rules point theirs at the mixin's own `runbook.md`. Your own alerts
> get their own runbook page.

> **In production:** the lab scrapes the scheduler, controller manager and
> etcd of a kind node it owns. On a managed cluster the provider decides what
> the control plane exposes, so check what your platform gives you, in [Part 14
> for EKS](../14-eks-in-production-a-to-z/) and [Part 16 for
> GKE](../16-gke-in-production-a-to-z/README.md), before you rely on rules that need those
> targets. Otherwise `KubeSchedulerDown` and its siblings fire for a target you
> never had.

> **In production:** size memory and retention from head series. The head
> block lives in memory and the WAL protects it, so read
> `prometheus_tsdb_head_series` first. Retention defaults to 15 days when
> neither a time nor a size is set, and the lab set 6 hours. One Prometheus is
> a single point of failure for alerting, so decide early whether you need the
> pair in [13.09][r-1309].

> **In production:** keep Prometheus data on a PersistentVolumeClaim. The lab
> uses an `emptyDir`, so every restart starts from an empty TSDB and the 6-hour
> retention keeps nothing across it. Use `volumeClaimTemplates` in the
> StatefulSet, and size the volume from the head series and the retention you
> choose.

> **In production:** name the labels that identify the object in every
> inhibit rule. The lab's `equal` list holds the alertname, the namespace and
> the claim. With `equal: [alertname]` alone, one critical alert mutes the
> warning for every other object with that alertname.

> **In production:** route by team, using the routing tree in [13.09][c13]. The
> lab sends critical alerts to `/page` and everything else to `/ticket`, and
> that is the smallest design that still separates a page from a ticket.

> **In production:** never put user, session or request ids in labels. Step 9a
> added a `user_id` label for 500 users, and each user became a series. The id
> is also personal data now sitting in the metrics store.

> **In production:** add an external dead man's switch. The Watchdog proves
> the pipeline only while the cluster can reach a receiver. An outside service
> still alarms when the cluster is down.

> **In production:** keep the lifecycle API off and reload with a signal or a
> rollout, as step 6c did. With the lifecycle API on, anyone who can reach
> Prometheus can ask it to reload its configuration. The same care applies to
> any exception to the baseline: node-exporter's `privileged` namespace has a
> registry entry with a reason and an expiry, as [05.09][c09] describes.

> **In production:** review the alert set when you review the SLOs. [06.07][c07]
> sets a next-review date at most one quarter ahead. Each alert needs an owner,
> a runbook and a reason to exist.

## Quick Reference

Secure forms only. The fragments carry no `kind:` line because they are parts
of a larger file.

**Render the mixin.** Run from the mixin checkout at a pinned tag. The same
expression with `prometheusRules` renders the recording rules.

```bash
jsonnet -S -e 'std.manifestYamlDoc((import "mixin.libsonnet").prometheusAlerts)' > kubernetes-alerts.yml
```

**Check and test the rules.** A lint finding still exits 0, so read the
output. Read `$?` straight after the command: through a pipe into `head`, the
exit code can be SIGPIPE's 141.

```bash
lint=$(promtool check rules render/kubernetes-rules.yml 2>&1); rc=$?; echo "$lint" | head -6; echo "exit=$rc"
promtool test rules platform.test.yaml
```

**TSDB status query.** The form step 9b used, run through the lab's `prom`
helper:

```bash
prom 'status/tsdb?limit=3' | jq -c '.data.seriesCountByMetricName'
```

**Relabel drop, on one metric's per-user series.** Drops the series before
they are stored.

```yaml
metric_relabel_configs:
  - source_labels: [__name__, user_id]
    regex: 'bookstore_http_requests_total;.+'   # the counter and the bad label
    action: drop
```

**`sample_limit` as the hard stop.** A scrape over the cap fails whole. `0`
means no limit.

```yaml
scrape_configs:
  - job_name: bookstore
    sample_limit: 500             # counted after metric relabeling
```

**Blackbox job skeleton.** The target moves into `__param_target`, as the
blackbox exporter's configuration describes.

```yaml
scrape_configs:
  - job_name: blackbox-http
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets: ["<url to probe>"]
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: "<blackbox exporter address>"
```

**Command table.** `prom`, `q`, `show_alerts` and `rlog` are the helpers from
step 6.

| Question | Command |
|---|---|
| Which alerts are firing? | `show_alerts` |
| Which targets are down? | `q 'up == 0' '.data.result[]\|.metric.job'` |
| Which targets are up, by job? | `prom targets` and the `jq` group from step 6 |
| Top series by metric name? | `prom 'status/tsdb?limit=10'` |
| Are the probes healthy? | `q 'probe_success'` |
| What reached the receiver? | `rlog 'alert=NAME'` |
| Is the dead man's switch alive? | `wget -qO- 'http://127.0.0.1:8080/deadman?max=60'` inside the receiver Pod |
| Do the rules pass? | `promtool check rules FILE` and `promtool test rules FILE` |
| Load a new Prometheus config | `kubectl -n NS rollout restart statefulset/prometheus` |

**Checklist for a platform alert.**

- The `for` value is the team's, not the lab's 30 seconds.
- The rule has a `runbook_url` that opens a maintained page.
- No user, session or request id is in its labels.
- `sample_limit` is set on every scrape job that can grow.
- Control-plane metrics bind to the node address and are limited by a host
  firewall, and the scraper authenticates with a token.
- The alert routes to an owning team, and only critical alerts page.
- An external dead man's switch watches the Watchdog.
- The lifecycle API is off, and any namespace above `restricted` has a
  registry entry with an expiry.

## Test your understanding

Try each one before opening the answer. The answer is the check.

### 1. Silent while a target fails

Why did KubeSchedulerDown stay silent while a target only failed scrapes?

<details markdown="1">
<summary>Answer</summary>

KubeSchedulerDown is `absent(up{job="kube-scheduler"})`. A target that is
still discovered keeps its `up` series at 0, so `absent()` returns nothing. A
scheduler that is down but still discovered is caught by
`KubeSchedulerInstanceUnreachable`, which is a separate alert. In the lab it
fired only when the static Pod manifest was removed and the target left
discovery, and the unit test in step 3b shows the same two cases.

</details>

### 2. What the dead man's switch can prove

What does the dead man's switch prove, and what can it not prove when the
check runs inside the cluster?

<details markdown="1">
<summary>Answer</summary>

It proves that the Watchdog stopped arriving within its limit, so something
between Prometheus, Alertmanager and the receiver broke. It cannot say which
part broke. Run inside the cluster, as in the lab, it dies with the cluster,
so nobody hears its silence. Only a check outside the cluster still alarms
when the cluster or its network is gone.

</details>

### 3. The post-relabel count

Why does sample_limit compare the post-relabel count, and why is up 0 when the
target answered?

<details markdown="1">
<summary>Answer</summary>

Storage receives the samples left after relabeling, so the limit measures
those. A drop rule removes series before the count and can change whether the
limit trips. Above the limit, Prometheus fails the whole scrape, and a failed
scrape records `up` as 0 even though the target answered.

</details>

### 4. A user id label

Why is a user id label a privacy problem, and which two controls stop it?

<details markdown="1">
<summary>Answer</summary>

The id is personal data inside the metrics store, readable by anyone who can
query it. It also grows with the user count. The two lab controls are the
relabel drop, which removes the metric before storage, and `sample_limit`,
which caps the damage if the drop is missing. Neither fixes the source. The
application must stop putting the id in labels.

</details>

### 5. The scheduler's /metrics

Why does the scheduler's /metrics return 403 without a token and 200 with one,
and why is 0.0.0.0 not a production setting?

<details markdown="1">
<summary>Answer</summary>

Without a token the request is treated as `system:anonymous`, which the
authorizer does not allow on `/metrics`, so it gets 403. The Prometheus
ServiceAccount's token has a ClusterRole that allows `get` on `/metrics`, so
it gets 200. Separately, `0.0.0.0` listens on every interface, so the endpoint
answers on every network the node has. Bind to the node address and restrict
the port.

</details>

### 6. node-exporter's namespace

Why does node-exporter sit in a privileged namespace, and what keeps that
exception small?

<details markdown="1">
<summary>Answer</summary>

It needs `hostNetwork` to read the node's conntrack table, and the baseline
forbids host namespaces, so the namespace must allow them. The exception stays
small when the namespace holds node-exporter alone, the Pod runs with the least
privilege it needs, and the exception has a registry entry with a reason and an
expiry date.

</details>

### 7. Only the critical alert pages

Why does only the critical filling-up alert reach the receiver?

<details markdown="1">
<summary>Answer</summary>

Alertmanager routes by severity. Critical alerts go to `/page`, which pages
someone, and warnings open a ticket. The filling-up alert in drill 3 is the
critical one, so it reaches the paging receiver. The routing decision lives in
the Alertmanager configuration, so changing a rule's severity changes where the
alert goes.

</details>

## Further reading

- [Alerting on SLOs][sre], Chapter 5 of the Google SRE Workbook.
- [Prometheus alerting rules][rules] and [unit testing for rules][unit].
- [Prometheus configuration][config] and [promtool][promtool].
- [Alertmanager README][am-ha].
- [kubernetes-mixin][mixin], its [README][mixin-readme] and
  [releases][mixin-rel]. The migration is in [KEP-5905][keps].
- [etcd mixin][etcd-mixin].
- [blackbox_exporter][bb-repo], its [configuration][bb-conf-md] and
  [releases][bb-rel].
- [CoreDNS metrics][coredns-metrics] and [CoreDNS cache][coredns-cache].
- [Kubernetes system metrics][k8s-metrics].
- [Watchdog runbook][watchdog].
- [Ports and protocols][ports], [Pod Security Standards][psa] and
  [kubeadm control-plane flags][kubeadm-flags].
- [node_exporter][ne-repo], its [default collectors][ne-enabled] and
  [releases][ne-rel].
- [Prometheus storage][storage], [HTTP API][api] and
  [target and series concepts][jobs].
- [Prometheus releases][prom-rel], [Alertmanager releases][am-rel] and
  [kube-state-metrics releases][ksm-rel].
- [go-jsonnet v0.22.0][gojsonnet] and [jsonnet-bundler releases][jb-rel].
- The [node-mixin][node-mixin] and the [prometheus-mixin][prom-mixin], the
  maintained alerts for hosts and for Prometheus itself.

[mixin]: https://github.com/kubernetes-sigs/kubernetes-mixin
[etcd-mixin]: https://github.com/etcd-io/etcd/tree/v3.7.4/contrib/mixin
[prom-absent]: https://prometheus.io/docs/prometheus/latest/querying/functions/#absent
[watchdog-runbook]: https://runbooks.prometheus-operator.dev/runbooks/general/watchdog/
[prom-api]: https://prometheus.io/docs/prometheus/latest/querying/api/
[am-ha]: https://github.com/prometheus/alertmanager#high-availability
[bb-config]: https://github.com/prometheus/blackbox_exporter#prometheus-configuration
[ne-default]: https://github.com/prometheus/node_exporter#enabled-by-default
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[r-1309-store]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md#which-long-term-store
[r-1309]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md
[km]: https://github.com/kubernetes-sigs/kubernetes-mixin
[etcdmix]: https://github.com/etcd-io/etcd/tree/v3.7.4/contrib/mixin
[promtool]: https://prometheus.io/docs/prometheus/latest/command-line/promtool/
[unittest]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[kubeadm]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/control-plane-flags/
[promconf]: https://prometheus.io/docs/prometheus/latest/configuration/configuration/
[watchdog]: https://runbooks.prometheus-operator.dev/runbooks/general/watchdog/
[c09]: ../05-security/09-running-security-on-a-platform-team.md
[prom-config]: https://prometheus.io/docs/prometheus/latest/configuration/configuration/
[blackbox]: https://github.com/prometheus/blackbox_exporter#prometheus-configuration
[node-exp]: https://github.com/prometheus/node_exporter#enabled-by-default
[c01]: 01-observability-metrics.md
[c04]: 04-autoscaling.md
[c07]: 07-slos-and-error-budgets.md
[c11-08]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[c13]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md
[storage]: https://prometheus.io/docs/prometheus/latest/storage/
[bb-repo]: https://github.com/prometheus/blackbox_exporter
[bb-rel]: https://github.com/prometheus/blackbox_exporter/releases
[cfg-lib]: https://raw.githubusercontent.com/kubernetes-sigs/kubernetes-mixin/version-1.6.0/config.libsonnet
[ne-enabled]: https://github.com/prometheus/node_exporter#enabled-by-default
[ne-repo]: https://github.com/prometheus/node_exporter
[ne-rel]: https://github.com/prometheus/node_exporter/releases
[coredns-metrics]: https://coredns.io/plugins/metrics/
[coredns-cache]: https://coredns.io/plugins/cache/
[absent]: https://prometheus.io/docs/prometheus/latest/querying/functions/#absent
[sre]: https://sre.google/workbook/alerting-on-slos/
[rules]: https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/
[unit]: https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/
[config]: https://prometheus.io/docs/prometheus/latest/configuration/configuration/
[api]: https://prometheus.io/docs/prometheus/latest/querying/api/
[jobs]: https://prometheus.io/docs/concepts/jobs_instances/
[prom-rel]: https://github.com/prometheus/prometheus/releases
[am-rel]: https://github.com/prometheus/alertmanager/releases
[ksm-rel]: https://github.com/kubernetes/kube-state-metrics/releases
[mixin-readme]: https://github.com/kubernetes-sigs/kubernetes-mixin#readme
[mixin-rel]: https://github.com/kubernetes-sigs/kubernetes-mixin/releases
[keps]: https://www.kubernetes.dev/resources/keps/5905/
[k8s-metrics]: https://kubernetes.io/docs/concepts/cluster-administration/system-metrics/
[ports]: https://kubernetes.io/docs/reference/networking/ports-and-protocols/
[psa]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[kubeadm-flags]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/control-plane-flags/
[gojsonnet]: https://github.com/google/go-jsonnet/releases/tag/v0.22.0
[node-mixin]: https://github.com/prometheus/node_exporter/tree/v1.13.1/docs/node-mixin
[prom-mixin]: https://github.com/prometheus/prometheus/tree/v3.16.0/documentation/prometheus-mixin
[jb-rel]: https://github.com/jsonnet-bundler/jsonnet-bundler/releases
[lt]: ../13-grand-capstone-bookstore-platform/09-observability-otel-tempo-loki-prometheus-grafana.md#which-long-term-store
[mixin-alerts]: https://github.com/kubernetes-sigs/kubernetes-mixin/tree/version-1.6.0/alerts
[thanos]: https://thanos.io/tip/thanos/design.md/
[mimir]: https://grafana.com/docs/mimir/latest/
[vmcluster]: https://docs.victoriametrics.com/victoriametrics/cluster-victoriametrics/
[ne-docker]: https://github.com/prometheus/node_exporter#docker
[bb-conf-md]: https://raw.githubusercontent.com/prometheus/blackbox_exporter/master/CONFIGURATION.md
