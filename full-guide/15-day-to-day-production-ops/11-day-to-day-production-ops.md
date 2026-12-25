# 15.11: Day-to-day production operations

> The weekly / monthly / quarterly cadence that turns "we ship code"
> into "we own production." Cost reviews every Monday; capacity
> reviews every other week; on-call reviews weekly; postmortem
> reviews monthly. Scaling decisions: when to add a NodePool, when to
> bump the system-node-group, when to enable Cluster Autoscaler in
> addition to Karpenter (mostly never). The 90-day check-in: do we
> still have the right cluster shape? The three production traps:
> the "no one owns ops" gap, the "we'll automate that later" trap,
> and the ops-time-vs-feature-time balance. It also builds one guarded
> auto-remediation on kind (an alert, a receiver, a dry-run, a rate limit,
> a human approval for a destructive step, a kill switch and an audit
> record) and counts toil from the alert history instead of from
> self-report.

**Estimated time:** ~30 min read · ~90 min hands-on (the scripted kind lab
in 6a to 6o runs in about 5.5 minutes)

**Prerequisites:** [Part 15 ch.10](./10-incident-response-and-on-call.md): the reactive side this chapter complements with the proactive side · [Part 14 ch.06](../14-eks-in-production-a-to-z/06-cost-guardrails.md): cost-review inputs · [Part 06 ch.06](../06-production-readiness/06-capacity-and-cost.md): proactive ops framing · [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): RBAC roles and bindings, which the remediation identities are made of · [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): a kind cluster

**Lab tier:** steps 0 to 6 describe AWS, Slack, PagerDuty and a production
cluster, and are illustrative: nothing in them ran. Steps 6a to 6o, in the
section "Alert-driven remediation with guard rails", are tier A: they run on
a kind cluster you already have (one node, Kubernetes v1.37.0) and only
against a cluster you own. The script is
[`labs/15-11-remediation.sh`](../examples/security-lab/labs/15-11-remediation.sh)
and the recording is
[`evidence/15-11.txt`](../examples/security-lab/evidence/15-11.txt). It ran
on a GitHub Actions runner (4 vCPU, about 16 GiB) with kind v0.33.0 and
kubectl v1.37.2, in about 5.5 minutes for the lab and about 7 minutes for the whole job, cluster setup included:
[run 50333285213](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50333285213).
It makes no cluster of its own, needs docker, kubectl and jq, and refuses
to start if any of its three `p15-11-*` namespaces exists, because its
cleanup deletes them. Run 1 failed four checks: `kubectl rollout restart`
has no `--dry-run` flag, so the dry-run Job failed, and the busybox in the
Alertmanager image could not resolve a name that ends in `.svc`. Run 2
failed two: `kubectl patch --dry-run=server` prints `patched` with no
"server dry run" suffix, and Alertmanager counted 9 attempted
notifications for 6 requests. The script now uses the full
`.svc.cluster.local` name, reads the Job's arguments for the dry-run
proof and compares requests. Run 3 failed that count check again. Runs
4 and 5 passed. After a review of the chapter, run 6 added three checks: an
approval is good for one run, a Job the receiver creates can run as the
cache runbook's ServiceAccount, and Prometheus counts alert episodes. The
recording is run 7, with 17 checks passed and 0 failed. After a second review,
run 7 added one assertion: the webhook check also requires that Alertmanager's
failed-request counter is 0.

**You'll know after this:**

- run the weekly/monthly/quarterly ops cadence (Monday cost review, biweekly
  capacity review, weekly on-call review, monthly postmortem review)
- make scaling decisions intentionally: when to add a NodePool, when to bump the
  system-node-group, when (mostly never) to add Cluster Autoscaler alongside
  Karpenter
- execute the 90-day check-in "do we still have the right cluster shape"
- avoid the three production traps (no one owns ops, "we'll automate that
  later", ops-time-vs-feature-time imbalance)
- measure team ops maturity via a small ratio dashboard (ops-time%,
  hotfix-PR-count, missed-postmortem-count)
- keep security controls from expiring quietly (exception renewals, access
  review, digest patch review)
- start a remediation Job from an Alertmanager webhook, with a dry-run, a rate
  limit, an approval, a kill switch and an audit record
- count toil from alert history instead of self-report

<!-- tags: day-2, finops, on-call, autoscaling, platform-engineering -->

## Why this exists

[Chapter 15.10](./10-incident-response-and-on-call.md) covered the
**reactive** side of operations: the page fires; the on-call
responds; the postmortem ships. This chapter covers the **proactive**
side: the work that makes incidents rarer in the first place.

The work is unglamorous. It is reviewing OpenCost dashboards on a
Monday morning to spot a 20 % budget drift. It is checking the
Karpenter consolidation history every other week to know whether the
cluster is right-sized. It is asking, every month, whether the
postmortem action items from last month actually shipped. None of
this work pages anyone; none of it shows up on a quarterly OKR
dashboard. **All of it is the difference between a platform that
runs steadily and a platform that drifts into incident-by-incident
firefighting.**

The discipline has a name in the SRE literature: **operational
toil**. Google SRE's claim is that a healthy SRE team spends at most
50 % of its time on toil; the other 50 % is engineering work that
reduces future toil. Our claim for the bookstore platform is more
modest: the platform team should spend **40 %** of its time on this
cadence (cost / capacity / on-call / postmortem reviews + scaling
decisions + the 90-day shape check-in); the remaining **60 %** on
platform features (the Argo CD upgrade; the new ML inference shape;
the Backstage scaffolder updates).

The 40/60 ratio is healthy for a **maturing** platform. New platforms
(first 6 months) trend higher on toil (60 %); mature platforms
(2+ years) trend lower (20-30 %). These are this guide's rule of thumb,
not survey data. If your team is over 60 % on toil
for more than a quarter, the toil itself is a platform feature gap:
something is missing from the platform that's forcing humans to
intervene. That's an action item.

> **In production:** Without this cadence, the platform team becomes
> a backlog-driven feature shop that only sees production when it
> breaks. Cost surprises compound silently; capacity ceilings get
> hit unexpectedly; postmortem action items pile up; the team that
> built the platform stops owning it. The remedy is the rhythm
> below: small, recurring, mechanical, with clear owners.

## Mental model

**Day-to-day production ops is a cadence at four periodicities:
weekly cost review, biweekly capacity review, weekly on-call review,
monthly postmortem review, each owned by a named role, each
producing a small artefact (a Slack message; a Loom; a doc), each
feeding the platform's next-sprint planning. Scaling decisions
happen at the cadence's intersection points; the 90-day check-in
asks the bigger question: do we still have the right cluster
shape?**

The cadence visualized:

- **Monday morning: weekly cost review (30 min).** The platform
  lead opens the OpenCost dashboard + the AWS Budgets dashboard.
  Compares last week's spend to budget. Flags any +20 % surprise.
  Posts a Slack message in `#platform-finops` with three numbers:
  total spend, $/tenant top-5, biggest week-over-week delta.
- **Every other Friday: biweekly capacity review (45 min).** The
  platform engineer-on-deck walks the Karpenter consolidation
  history + cluster CPU/memory headroom + per-NodePool utilization.
  Decides: are we sized for the next two weeks of load? Are there
  any pools running consistently below 30 % utilization (delete)
  or consistently above 80 % (resize)?
- **Friday afternoon: weekly on-call review (30 min).** The
  outgoing primary + the platform lead review the week's pages.
  Pages-per-shift; time to acknowledge; MTTR (mean time to resolve);
  any pages that should have been a different severity.
  Output: a list of alert-hygiene action items + the handoff doc
  for next week.
- **First Tuesday of each month: monthly postmortem review (60
  min).** The platform lead walks the team through last month's
  postmortems. For each: is the action-item closure rate >80 %?
  Are there recurring root causes? Output: a quarterly platform
  health doc + 1-3 strategic action items for the next quarter.

The non-cadence work that fits inside the cadence:

- **Scaling decisions.** When the capacity review surfaces "this
  NodePool is consistently at 85 %," the decision is "add capacity
  to this pool" or "add a new pool." The decision tree is in the
  next sub-section.
- **Cluster-shape decisions.** Every 90 days the platform lead
  asks: are we still on the right Kubernetes version? The right
  instance types? The right NodePool count? The right region
  spread? The 90-day check-in is the cadence point that's about
  the cluster's strategic shape, not its tactical operations.

The trap to keep in view: **the cadence will atrophy if no one owns
it**. The "no one owns ops" anti-pattern is the failure mode where
the cadence is on paper but no one runs the Monday cost review;
nobody runs the Friday on-call review; the monthly postmortem
review slips three months. The defence is the explicit
**rota** for each cadence point: the platform lead owns the
Monday cost review; the on-call primary owns the Friday on-call
review; the platform lead owns the monthly postmortem review.
**Names attached to each cadence point; no name = no review = no
discipline.**

### Scaling decisions: the decision tree

The capacity review can surface four signals; each maps to a scaling
decision:

1. **NodePool consistently at >80 % utilization.** Decision: **bump
   the pool's max size** (Karpenter `limits.cpu`, `limits.memory`).
   This is the most common scaling decision; bumping the limits is
   safe because Karpenter still consolidates when load drops.
2. **A workload type doesn't fit any existing NodePool's
   requirements.** Decision: **add a new NodePool**. Examples: a
   GPU workload arrived; a workload needs ARM nodes (separate from
   the existing x86 pool); a workload has a hard zone affinity.
   The new pool is additive; the existing pools are untouched.
3. **System-node-group at >70 % memory.** Decision: **bump the
   system-node-group instance size**. The system-node-group hosts
   the kube-system + Karpenter + LB controller + CoreDNS pods;
   under-provisioning here ripples to every workload pod. Resize
   to the next-larger instance class (m6i.large → m6i.xlarge);
   roll the nodes one at a time.
4. **Cluster CPU/memory headroom approaches 0 during peak**.
   Decision: **raise the Karpenter NodePool's `limits` AND widen its
   `requirements` to larger instance sizes.** `nodeClassRef` points at an
   EC2NodeClass (AMI, subnets, security groups); it does not choose instance
   types. Without the first, Karpenter won't add nodes; without the second,
   the nodes Karpenter adds will hit the same per-node size limit.

The decision **not** to make: **enabling Cluster Autoscaler
alongside Karpenter**. This is almost never the right call.
Karpenter already does what Cluster Autoscaler does, more
efficiently (Karpenter provisions nodes directly via the cloud
provider's EC2 API; Cluster Autoscaler relies on ASGs). Running
both doubles the operational complexity for no gain. The one case
where you'd run both: a transition period where you're migrating
from Cluster Autoscaler to Karpenter and need to keep CA running
on legacy node groups while Karpenter takes over. The transition
should take weeks, not months.

## Threats and controls

The cadence is also a set of controls, and a control nobody reviews decays.
These are the threats that decay brings. The reviews in this chapter are the
controls against them.

| Threat | Control | Deeper |
|---|---|---|
| A security exception outlives its reason. A namespace stays at `baseline` or `privileged` after the workload that needed it is gone | Every exception carries a reason and an expiry no more than 12 months out. The monthly review renews or removes each one before it lapses | [05.02](../05-security/02-pod-security.md) for the Pod Security levels |
| A grant made for one incident is still bound months later | A quarterly access review of cluster-admin and standing bindings, in the 90-day check-in | [05.01](../05-security/01-authn-authz-rbac.md) for RBAC, [15.09](09-hotfix-workflow-and-breakglass.md) for breakglass |
| A pinned image falls behind its patch, and the pin never moves | A monthly patch review: compare each digest pin with its upstream image. A patched digest ships as a pull request through the pipeline | [15.04](04-multi-environment-promotion.md) for digest promotion, [15.02](02-application-cicd-pipelines.md) for the pipeline |
| An alert webhook that starts Jobs is a remote control for the cluster | A bearer token on the webhook, a NetworkPolicy that admits only Alertmanager, one ServiceAccount per runbook, and an audit record that cannot be edited. A Job-create right is an escalation path to every ServiceAccount in the namespace, so an admission policy limits which Jobs may start | [Alert-driven remediation](#alert-driven-remediation-with-guard-rails-kind) (6c, 6e, 6k), [05.01](../05-security/01-authn-authz-rbac.md) for RBAC, [05.07](../05-security/07-admission-control-and-policy-as-code.md) for the admission policy |

## Diagrams

### Diagram A: the four cadence loops (Mermaid)

```mermaid
flowchart TB
    subgraph weekly["Weekly"]
        cost["Monday<br/>cost review<br/>(platform lead)"]
        oncall["Friday<br/>on-call review<br/>(outgoing primary)"]
    end
    subgraph biweekly["Biweekly"]
        cap["Every other Friday<br/>capacity review<br/>(eng-on-deck)"]
    end
    subgraph monthly["Monthly"]
        pm["First Tuesday<br/>postmortem review<br/>(platform lead)"]
    end
    subgraph quarterly["Quarterly / 90-day"]
        shape["90-day check-in<br/>cluster-shape review<br/>(platform lead)"]
    end

    cost --> next["Sprint planning<br/>(action items)"]
    oncall --> next
    cap --> next
    pm --> next
    shape --> roadmap["Quarterly roadmap"]
    next -.-> cost
    roadmap -.-> next
    %% order: weekly next
```

### Diagram B: the scaling-decision tree (ASCII)

```text
CAPACITY-REVIEW OBSERVATION                                   DECISION
─────────────────────────────────────────────────────────     ──────────────────────────────────────────────
A single NodePool is at >80% utilization for the last 7 days  Bump that pool's max limits (limits.cpu, limits.memory)
A workload doesn't fit any existing NodePool's requirements   Add a NEW NodePool (additive; existing pools untouched)
System-node-group is at >70% memory                          Bump system-node-group instance size (m6i.large -> xlarge)
Cluster headroom approaches 0 during peak                     Raise Karpenter limits AND widen NodePool requirements to larger sizes
NodePool is consistently below 30% utilization               Delete the pool (or merge into a sibling pool)
A workload would benefit from spot pricing                   Add a spot NodePool with the workload's matching requirements
─────────────────────────────────────────────────────────     ──────────────────────────────────────────────
THE DECISION NOT TO MAKE: enable Cluster Autoscaler alongside Karpenter.
  Karpenter already does CA's job, more efficiently. The only case to
  run both: a transition period (weeks, not months) during migration.
```

### Diagram C: the 40/60 toil-vs-feature balance (Mermaid)

```mermaid
pie title Platform team time allocation (mature platform)
    "Toil / ops cadence (target 40%)" : 40
    "Platform features (target 60%)" : 60
```

```text
HEALTHY-RATIO RANGES (by platform maturity)
──────────────────────────────────────────────────────────────────
< 6 months (greenfield)        toil 60%   features 40%
6-24 months (maturing)         toil 40%   features 60%       <- v2 target
2+ years (mature)              toil 20-30% features 70-80%
──────────────────────────────────────────────────────────────────
If toil >60% for a quarter, the toil itself is a platform gap.
The next sprint's biggest feature: automate the highest-volume toil.
```

## Hands-on with the Bookstore Platform

> **Not run.** These steps reach your production cluster, your cloud
> console, Slack and PagerDuty. This guide did not run them against any
> cloud or chat service. The outputs shown are illustrative. Steps 6a to
> 6o, in the guarded remediation section after step 6, are the exception.
> They ran on a kind cluster (tier A), and their outputs come from the lab
> recording in [`evidence/15-11.txt`](../examples/security-lab/evidence/15-11.txt).

### 0. Prerequisites

- [Chapter 15.10](./10-incident-response-and-on-call.md) ran. The
  `incident/` artefact tree exists; PagerDuty + Alertmanager wired;
  postmortems are being written.
- [Part 13 ch.10](../13-grand-capstone-bookstore-platform/10-cost-opencost-per-tenant-finops.md)
  ran. OpenCost is installed; the per-tenant cost dashboard is
  accessible at
  `https://grafana.bookstore-platform.example.com/d/opencost`.
- Karpenter is installed (from the bookstore-platform Terraform tree in
  `examples/bookstore-platform/terraform/`) and the cluster has at least
  one NodePool.
- The platform team has at least 3 engineers (otherwise the
  cadence below is over-engineered; with < 3 engineers the entire
  team does ad-hoc reviews).
- Your own egress address in `cluster_endpoint_public_access_cidrs` for
  every `terraform plan`, `apply` and `destroy` on this tree. It has no
  default. Put the line in a `terraform.tfvars` in the tree, which git
  ignores and Terraform loads by itself, or export
  `TF_VAR_cluster_endpoint_public_access_cidrs='["203.0.113.7/32"]'`
  (a documentation address; use yours).

### 1. Set up the Monday cost-review template

Create the cost-review template doc that the platform lead fills
in each Monday:

```bash
cat > docs/cost-reviews/template.md << 'EOF'
# Cost review — Week of YYYY-MM-DD

> Filled by: <platform-lead-name>
> Posted to: #platform-finops

## Numbers

- **Total spend (last 7 days):** $<X>  (last week: $<Y>, delta: <PCT>%)
- **Forecast vs. budget (this month):** $<X> / $<Y> (<PCT>%)
- **Top 5 tenants by spend:**
  | Rank | Tenant | $/week | Δ vs last week |
  |------|--------|--------|----------------|
  | 1    | <name> | $<X>   | <PCT>%         |
  | 2    | <name> | $<X>   | <PCT>%         |
  | 3    | <name> | $<X>   | <PCT>%         |
  | 4    | <name> | $<X>   | <PCT>%         |
  | 5    | <name> | $<X>   | <PCT>%         |

## Surprises (deltas > 20%)

- <observation 1>
- <observation 2>

## Action items
- <action 1; owner; due>

EOF
```

Run the first review:

```bash
# Open OpenCost dashboard (per-tenant breakdown)
open https://grafana.bookstore-platform.example.com/d/opencost

# Open AWS Cost Explorer (cluster-level + non-cluster)
open https://console.aws.amazon.com/cost-management/home

# Open AWS Budgets dashboard
open https://console.aws.amazon.com/billing/home#/budgets

# Copy the template; fill in the numbers
cp docs/cost-reviews/template.md docs/cost-reviews/$(date -u +%Y-%m-%d).md
$EDITOR docs/cost-reviews/$(date -u +%Y-%m-%d).md

# Post to Slack via webhook (or copy-paste)
curl -X POST -H 'Content-Type: application/json' \
  -d "{\"text\":\"$(cat docs/cost-reviews/$(date -u +%Y-%m-%d).md)\"}" \
  $SLACK_WEBHOOK_PLATFORM_FINOPS
```

`$SLACK_WEBHOOK_PLATFORM_FINOPS` is the incoming webhook URL of your own Slack
channel. Set it before you run the block.

The 30-minute target: 5 minutes opening dashboards, 15 minutes
inspecting, 10 minutes writing + posting. Anything past 45 minutes
means the dashboards are too dense; tune the dashboard, not the
review.

The first 4 weeks of cost reviews are typically the most painful: a
lot of surprises surface from prior under-monitoring. By week 8 the
deltas should stabilize; persistent surprises = a platform feature
gap (e.g. "we don't have per-namespace egress-cost attribution; we
keep getting surprised by NAT spend").

### 2. Set up the biweekly capacity review

The capacity review walks the Karpenter consolidation history + the
cluster headroom:

```bash
# Karpenter's disruption decisions over 14 days, by NodePool and reason (the
# "did pods get bin-packed, or did Karpenter add nodes?" question). Pod logs
# do not keep 14 days of history, so read the controller's counter from
# Prometheus. If your retention is shorter than 14 days, shorten the window.
#   sum by (nodepool, decision, reason) (
#     increase(karpenter_voluntary_disruption_decisions_by_nodepool_total[14d]))

# Cluster-wide CPU/memory utilization (last 14 days)
# (assuming kube-prometheus-stack installed)
kubectl -n monitoring port-forward svc/prometheus-operated 9090:9090 &

# Peak cluster CPU over 14 days, in the Prometheus UI:
#   quantile_over_time(0.95,
#     (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m])))[14d:5m])

# NodePool inventory
kubectl get nodepool -o json | jq -r '.items[].metadata.name'
# general
# spot
# graviton

# Per-NodePool CPU use against its limit, from Karpenter's metrics
# (karpenter_nodepools_usage and karpenter_nodepools_limit), in Prometheus:
#   sum by (nodepool) (karpenter_nodepools_usage{resource_type="cpu"})
#     / sum by (nodepool) (karpenter_nodepools_limit{resource_type="cpu"})

# Right-sizing recommendation from VPA (if installed; ch.13.10)
kubectl get verticalpodautoscaler -A -o json | jq \
  '.items[] | {name: .metadata.name, lower: .status.recommendation.containerRecommendations[0].lowerBound, target: .status.recommendation.containerRecommendations[0].target, upper: .status.recommendation.containerRecommendations[0].upperBound}'
```

Decide based on the decision tree. For a measured planning rate per Pod and
node counts with headroom for N+1 and for a zone loss, see
[06.06, section 7](../06-production-readiness/06-capacity-and-cost.md#7-load-the-knee-and-the-headroom-arithmetic).
The examples below are illustrative, not observed on any cluster:

```text
Observation: general at 84% of its CPU limit for 9 of the last 14 days.
Decision: raise the general pool's CPU limit from 200 to 320.

Observation: spot at 22% of its CPU limit for the last 14 days.
Decision: merge the spot pool into general (delete the spot pool).

Observation: system node group at 71% memory.
Decision: bump from m6i.large to m6i.xlarge; roll one node at a time.
```

Output: a doc in `docs/capacity-reviews/YYYY-MM-DD.md` + the
Terraform PRs to land the decisions:

```bash
# The biweekly Friday: open Terraform PRs for the decisions
cd examples/bookstore-platform/terraform/
$EDITOR karpenter-pools.tf
# raise the general pool's CPU limit (karpenter_general_cpu_limit)
git checkout -b "capacity/2026-05-22-raise-general-limit"
git commit -am "capacity: raise general NodePool CPU limit"
git push -u origin "capacity/2026-05-22-raise-general-limit"
gh pr create --title "Capacity review 2026-05-22: raise general limit" \
  --body "From capacity review on 2026-05-22. The general pool was at 84% of its CPU limit for 9 of the last 14 days."
```

The capacity review is the discipline that turns "Karpenter is
magic and handles everything" into "Karpenter is a tool we use
deliberately." Karpenter handles the tactical decisions
(bin-packing); the capacity review handles the strategic decisions
(NodePool inventory).

### 3. Set up the weekly on-call review

The on-call review happens Friday afternoon before the handoff doc
is finalized. The outgoing primary walks the week's pages:

```bash
# Open PagerDuty incident log for the rotation, last 7 days
# GNU date: date -u -d '7 days ago' +%Y-%m-%d  |  macOS: date -u -v-7d +%Y-%m-%d
open "https://your-org.pagerduty.com/incidents?status=all&since=$(date -u -d '7 days ago' +%Y-%m-%d)&until=$(date -u +%Y-%m-%d)"

# Compute time to acknowledge and MTTR from the PagerDuty data
# Time to acknowledge = mean(ack_time - alert_time). PagerDuty records
# no fault start time, so this is the nearest measure to MTTD.
# MTTR = mean(resolve_time - alert_time)
# (PagerDuty's reports tab has these; or pull via API)

# Walk each incident:
#   - Was the severity right?
#   - Did the runbook work? (any gaps?)
#   - Should the alert have been a different severity? (alert-hygiene action item)
#   - Is the postmortem on track? (P0/P1 only)
```

The output: a section in the on-call handoff doc
([`oncall-handoff-template.md`](../examples/bookstore-platform/incident/oncall-handoff-template.md))
that walks the incoming primary through the week. Figures are illustrative:

```markdown
## On-call review — week of 2026-05-19

- P0 count: 0 (last week: 1)
- P1 count: 2 (last week: 3)
- Total pages: 17 (last week: 23)
- Time to acknowledge: 47 sec
- MTTR (P0+P1): 38 min
- Alert-hygiene action items added: 3 (PLAT-1342, 1343, 1344)
```

The trends matter more than the absolute numbers. A team that's
been going for 6 months should see time to acknowledge trending down (better
alerting); MTTR trending down (better runbooks + automation); page
count trending down (better alert hygiene). If any trend reverses,
flag at the next monthly postmortem review.

### 4. Set up the monthly postmortem review

The first Tuesday of each month, the platform lead runs a 60-minute
review:

```bash
# Pull all postmortems from the last month
ls -la docs/postmortems/INC-2026-04-*.md

# For each: check the action-item closure rate
# Open each, count the action items, count the ones with status=closed
# (or use the GitHub Project board if action items are filed as issues)
```

Walk each postmortem with the team:

1. **What was the root cause?** (5 Whys, one slide each)
2. **Were the action items shipped?** (specifically: the P1 items
   from each postmortem)
3. **Is there a pattern?** (3 postmortems in a row with the same
   root cause = the platform has a recurring gap; this becomes a
   quarterly OKR)
4. **Are any action items stuck?** (item with no progress for >2
   sprints; either re-prioritize or close as "won't do")

The same slot runs two control checks, because an expiring control pages
no one. Renew or remove every exception that expires before the next review:
renew it with a new reason, or remove it. This guide keeps its own registry in
`security/namespace-exceptions.yaml`, and its CI runs `make gates-registry`,
which fails an entry whose expiry has passed. For each third-party image,
compare its digest pin with the upstream tag it came from. A patched digest
ships as a pull request through the pipeline, not as an in-place edit.

The read-only commands for both checks are below. The output is illustrative,
not captured.

```bash
# Exceptions: the namespaces above restricted, with their levels and expiry
kubectl get ns -L pod-security.kubernetes.io/enforce
yq '.exceptions[] | [.namespace, .level, .expires] | @tsv' security/namespace-exceptions.yaml

# Digest pins: the digest each manifest pins, and the digest the upstream
# tag resolves to today. A difference means a patch is available.
grep -rhoE 'image: [^ ]+@sha256:[0-9a-f]{64}' helm/ | sort -u
crane digest <IMAGE>:<UPSTREAM_TAG>
```

`<IMAGE>:<UPSTREAM_TAG>` is one image and its upstream tag from the manifests.

```text
# Illustrative output of the yq command (not captured):
falco	privileged	2027-06-30
```

Output: a quarterly platform health doc updated with:

- Action-item closure rate this month (target >80 %)
- Top 3 recurring root causes
- Strategic action items for next quarter

The discipline: **the postmortem review IS the closure-rate
audit**. If items aren't shipping, the review surfaces it; the
team agrees on whether to re-commit or close-as-won't-do; the doc
captures the decision.

### 5. The 90-day check-in

Every 90 days the platform lead runs the cluster-shape check-in.
This is a deeper review than the monthly postmortem; it asks
strategic questions about the platform itself:

```text
QUESTION                                                    OWNER FOR DECISION    ARTEFACT
─────────────────────────────────────────────────────────   ──────────────────    ────────────────────
Are we still on a supported Kubernetes version?            Platform lead         Version-bump PR if not
(Check the standard-support end date for each version you run.)
Are the instance families we use still the best fit?       Platform lead          Karpenter NodePool update
(e.g. m6i -> m7i; arm available; spot effective)
Is the NodePool inventory still right?                     Platform eng           Add / merge / delete pools
(How many active pools? Are any dormant for >60 days?)
Is the region spread still right?                          Platform lead          Multi-region rollout PR
(Are we still single-region? Should we be multi-?)
What's the cluster's CRD inventory?                        Platform eng           CRD-audit PR
(How many CRDs are installed? Any orphans? Any old ones?)
What's the LoadBalancer / IngressClass inventory?          Platform eng           Lb/Ingress audit
What's the storage-class default + cost trajectory?       Platform eng           Storage class review (ch.14.04)
Are we still happy with the auth + admission stack?       Security eng           Admission policy audit
Who still holds cluster-admin and standing grants?      Security eng           RBAC audit PR, breakglass check
─────────────────────────────────────────────────────────   ──────────────────    ────────────────────
```

The access row needs a query, not a memory. These commands only read:

```bash
# Subjects bound to cluster-admin or the platform admin role, cluster-wide
kubectl get clusterrolebindings -o json | jq -r '
  .items[] | select(.roleRef.name=="cluster-admin" or .roleRef.name=="bookstore-platform-admin")
  | .metadata.name as $b | (.subjects // [])[] | "\($b)\t\(.kind)\t\(.name)"'

# The same, for namespaced RoleBindings
kubectl get rolebindings -A -o json | jq -r '
  .items[] | select(.roleRef.name=="cluster-admin" or .roleRef.name=="bookstore-platform-admin")
  | "\(.metadata.namespace)/\(.metadata.name)" as $b | (.subjects // [])[] | "\($b)\t\(.kind)\t\(.name)"'

# On EKS, the access entries that map IAM principals into the cluster
aws eks list-access-entries --cluster-name <CLUSTER>
```

`<CLUSTER>` is the name of your EKS cluster.

Every line the commands print is a standing grant to review. A group subject
is a Keycloak group in this guide, so its members need the same review in the
identity provider.

Output: a `docs/cluster-shape/YYYY-QN.md` doc + a roadmap of
strategic action items for the next quarter. The 90-day check-in
is often where the platform team commits to multi-month projects
(version upgrade; multi-region rollout; CNI migration).

### 6. Calibrating the 40/60 split

After the first 90 days running this cadence, measure the team's
actual time split:

```text
HOW TO MEASURE
1. Each engineer tags their time at the end of each week:
     - Time spent on the cadence (cost / capacity / on-call / postmortem reviews)
     - Time spent on incident response (the pages + the postmortems)
     - Time spent on platform features (the planned roadmap work)
   Total = 40 hours/week.
2. Aggregate across the team monthly.
3. Compare to the target ratio for your maturity level.
```

If the toil ratio is >60 % for a quarter, run a **toil reduction
sprint**: the platform team spends 2 weeks doing nothing but
automating the highest-volume toil. The classic toil-reduction wins:

- Automate the runbook (turn a 6-step manual runbook into a single
  command).
- Auto-remediation for the most common page, with a dry-run, a rate
  limit, a kill switch and an audit record (see
  [Alert-driven remediation with guard rails](#alert-driven-remediation-with-guard-rails-kind)).
- Tune the noisy alerts that dominate page volume.

Re-measure after the sprint; if the toil ratio drops below 50 %,
the sprint paid off; if not, the team needs to surface the toil
sources more honestly.

### Alert-driven remediation with guard rails (kind)

**Run it with its script.** The blocks in steps 6a to 6o show what
[labs/15-11-remediation.sh](../examples/security-lab/labs/15-11-remediation.sh)
runs, so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/15-11-remediation.sh`.
It needs a `kind-` context on a cluster you own.

Steps 0 to 6 above are illustrative: nothing in them ran. This section
ran, as the Lab tier paragraph at the top of the chapter says. The
transcript's `kubectl config current-context` prints `kind-bookstore`. The
lab adds 181 MiB to the kind node container (523 MiB before, 704 MiB with
the lab). Each block below that shows output quotes
[`evidence/15-11.txt`](../examples/security-lab/evidence/15-11.txt), and
lines the script echoes but the reader does not type are left out and
marked `# ...`. The `check ok:` lines come from the script, not from the
commands.

Two things are in the script and not on this page. The script sets the
shell variables `$work` (a temporary directory that holds the files it
generates), `$TOKEN` (the webhook token), `$APPROVAL` (the name of the
approval the record asks for), `$KUBECTL_IMAGE` (the pinned kubectl image
that Jobs run) and `$A` (the name of one audit record), and
it defines two helpers, `waitfor SECONDS COMMAND` (poll every 3 seconds
until the command succeeds) and `count SELECTOR` (count the audit records
that match a label selector). And the manifests of the
worker, Prometheus and Alertmanager Deployments and the worker's Service
are in
[`labs/15-11-remediation.sh`](../examples/security-lab/labs/15-11-remediation.sh),
not here, because they are long and repeat the receiver's baseline field for
field. The commands that apply them are shown, and every other manifest the
lab applies is shown in full.

Step 6 above lists auto-remediation as a toil win. This section builds
one, and it starts a Job only under guard rails. The chain is: a rule
fires in Prometheus,
Alertmanager posts the alert to a small receiver, the receiver decides
with one short function, and for a yes it starts a Kubernetes Job that
runs under a ServiceAccount made for that runbook. Each decision goes to
an audit record that the receiver cannot edit. The guard rails are a
dry-run mode, a rate limit, a kill switch and a human approval for the
one destructive runbook. The alert path itself, from the rule to the
Alertmanager route to a webhook receiver, is built in
[06.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md).
Here only the receiver and the guard rails are new.

#### Why a receiver and not Argo Events

[13.08](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)
uses an Argo Events Sensor with a `rateLimit` for drift retraining. A
Sensor trigger has a `rateLimit`; the dry-run mode, the kill switch, the
approval and the audit record would have to be built into whatever the
trigger starts, and this lab did not build them. This section uses a
receiver instead, because of the Pod count. An EventSource and a Sensor
need an EventBus in the namespace first
([EventBus](https://argoproj.github.io/argo-events/eventbus/eventbus/)).
The bus can be NATS Streaming, JetStream or Kafka. NATS Streaming, which
the `native` example uses, reached end of life in June 2023 and is
deprecated in favour of JetStream. The JetStream example "brings up a
Jetstream StatefulSet with 3 replicas in the namespace"
([JetStream](https://github.com/argoproj/argo-events/blob/master/docs/eventbus/jetstream.md)).
So with the default three-replica bus the install is the controller,
three bus Pods, the EventSource and the Sensor: six Pods before the first
alert. The native NATS Streaming bus cannot go below 3 replicas. A
JetStream bus can be set to one replica (the controller accepts 1, or 3
and more,
[validate.go](https://github.com/argoproj/argo-events/blob/master/pkg/reconciler/eventbus/validate.go)),
which gives up high availability and still leaves four Pods against one.
A Kafka bus has no bus Pods of its own, because it needs a Kafka
cluster that you run separately
([Kafka](https://github.com/argoproj/argo-events/blob/master/docs/eventbus/kafka.md)),
so the count does not apply to it. The lab did not install any of them
(see "Cited, not run" below). The receiver here is one Pod of 15 MiB.
The receiver does not fix anything. It decides, and it starts a Job that
does the fix.

### 6a. Three namespaces at restricted

Three namespaces hold the lab. `p15-11-app` holds the worker.
`p15-11-ops` holds Prometheus, Alertmanager, the receiver, the
remediation config and the audit records. `p15-11-approvals` holds the
approvals, in its own namespace, so the receiver has no reason to write
there. Each namespace carries the Pod Security labels at `restricted`,
as in the baseline from [01.01](../01-core-workloads/01-pods.md).
Every workload gets its own ServiceAccount, and the ServiceAccount turns
token automount off. Only the receiver, and the Jobs it starts (6d), turn it
back on, because they call the API. The field-by-field reasons are in 01.01 and
are not repeated here.

```bash
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container before the lab: {{.MemUsage}} memory' "$NODE"
kubectl config current-context
for ns in p15-11-ops p15-11-app p15-11-approvals; do
  kubectl create namespace "$ns"
  kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
kubectl get ns -L pod-security.kubernetes.io/enforce | grep 'NAME\|p15-11'
```

<!-- gate: output -->
```text
node container before the lab: 523MiB / 15.61GiB memory
# ...
kind-bookstore
namespace/p15-11-ops created
namespace/p15-11-ops labeled
namespace/p15-11-app created
namespace/p15-11-app labeled
namespace/p15-11-approvals created
namespace/p15-11-approvals labeled
NAME                 STATUS   AGE   ENFORCE
p15-11-app           Active   0s    restricted
p15-11-approvals     Active   0s    restricted
p15-11-ops           Active   0s    restricted
```

Each workload and each runbook gets its own ServiceAccount. The two
`remediate-*` accounts belong to the runbooks, and the `receiver`
account is the one that starts Jobs.

```bash
for p in "p15-11-app worker" "p15-11-ops prometheus" "p15-11-ops alertmanager" "p15-11-ops receiver" \
         "p15-11-ops remediate-restart" "p15-11-ops remediate-reset-cache"; do
  set -- $p
  printf 'apiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: %s}\nautomountServiceAccountToken: false\n' "$2" "$1" | kubectl apply -f -
done
```

<!-- gate: output -->
```text
serviceaccount/worker created
serviceaccount/prometheus created
serviceaccount/alertmanager created
serviceaccount/receiver created
serviceaccount/remediate-restart created
serviceaccount/remediate-reset-cache created
```

### 6b. A worker with two metrics, behind a default-deny door

The worker serves two numbers for the rules to read:
`app_queue_depth` and `app_cache_corrupt`. The lab sets them by hand
with the `printf` commands in 6f to 6j, so the alerts are predictable.
A default-deny ingress NetworkPolicy sits in front of the worker, and one
sits in the ops namespace
([02.06](../02-networking/06-network-policies.md) teaches default-deny). The only ingress the policies allow is
Prometheus to the worker, Alertmanager to the receiver and Prometheus to
Alertmanager. 6e tests the receiver's door.

```bash
kubectl apply -f "$work/worker.yaml"
kubectl rollout status deployment/worker -n p15-11-app --timeout=180s
```

<!-- gate: output -->
```text
configmap/worker-cache-index created
deployment.apps/worker created
service/worker created
Waiting for deployment "worker" rollout to finish: 0 of 1 updated replicas are available...
deployment "worker" successfully rolled out
```

The empty `podSelector` in the first policy selects every Pod in its
namespace, so it allows no ingress, and each `allow-` policy opens one
path ([02.06](../02-networking/06-network-policies.md)).

```bash
kubectl apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p15-11-app}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-prometheus-to-worker, namespace: p15-11-app}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: worker}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p15-11-ops}}
          podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p15-11-ops}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-alertmanager-to-receiver, namespace: p15-11-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: receiver}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: alertmanager}}}]
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-prometheus-to-alertmanager, namespace: p15-11-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: alertmanager}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{port: 9093}]
YAML
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-prometheus-to-worker created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-alertmanager-to-receiver created
networkpolicy.networking.k8s.io/allow-prometheus-to-alertmanager created
```

### 6c. The guard rails as data, and who may do what

The guard rails live in one ConfigMap, `remediation-config`. Its `mode`
is `dry-run`, `enforce`, or anything else, which means off. The lab
sets a rate limit of 600 seconds for one run of a runbook, and an
approval window of 900 seconds. Two runbooks map an alert to a Job:
`restart-worker` for `WorkerQueueStuck` patches the restart annotation
on the worker Deployment, and `reset-cache` for `WorkerCacheCorrupt`
deletes the `worker-cache-index` ConfigMap. The second one is
destructive.

Each runbook gets a ServiceAccount and a Role for one object. A Role
can name one object for `get`, `patch` and `delete`. Kubernetes does not
let `resourceNames` restrict `create`
([RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/#referring-to-resources)),
so an approver who may create approvals can create any of them, and only
in the approvals namespace. The `can-i` checks below test the matrix.

The settings come first. The receiver replaces `@NOW@` in the restart
runbook with the current time when it builds the Job, and `args` is what
the Job's `kubectl` runs.

```bash
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: remediation-config, namespace: p15-11-ops}
data:
  mode: dry-run            # dry-run, enforce, or anything else: off
  rateLimitSeconds: "600"  # one executed run per runbook in this window
  approvalSeconds: "900"   # a human approval is good for this long
  runbooks: |
    {"WorkerQueueStuck": {"id": "restart-worker", "destructive": false,
       "serviceAccount": "remediate-restart",
       "args": ["patch", "deployment/worker", "-n", "p15-11-app", "--type", "merge", "-p",
                "{\"spec\": {\"template\": {\"metadata\": {\"annotations\": {\"kubectl.kubernetes.io/restartedAt\": \"@NOW@\"}}}}}"]},
     "WorkerCacheCorrupt": {"id": "reset-cache", "destructive": true,
       "serviceAccount": "remediate-reset-cache",
       "args": ["delete", "configmap/worker-cache-index", "-n", "p15-11-app", "--ignore-not-found"]}}
YAML
```

<!-- gate: output -->
```text
configmap/remediation-config created
```

The Roles come next. Each runbook's Role names one object. The receiver
gets four small ones: create and list ConfigMaps for the audit records,
get its own config, create Jobs, and get ConfigMaps in the approvals
namespace to look for an approval. The approver is a user name, bound only
in the approvals namespace, with `create` and `get` on ConfigMaps.

```bash
kubectl create role restart-worker -n p15-11-app --verb=get,patch --resource=deployments.apps --resource-name=worker
kubectl create rolebinding restart-worker -n p15-11-app --role=restart-worker --serviceaccount=p15-11-ops:remediate-restart
kubectl create role reset-cache -n p15-11-app --verb=get,delete --resource=configmaps --resource-name=worker-cache-index
kubectl create rolebinding reset-cache -n p15-11-app --role=reset-cache --serviceaccount=p15-11-ops:remediate-reset-cache
kubectl create role receiver-audit -n p15-11-ops --verb=create,list --resource=configmaps
kubectl create role receiver-config -n p15-11-ops --verb=get --resource=configmaps --resource-name=remediation-config
kubectl create role receiver-jobs -n p15-11-ops --verb=create --resource=jobs.batch
for r in receiver-audit receiver-config receiver-jobs; do
  kubectl create rolebinding $r -n p15-11-ops --role=$r --serviceaccount=p15-11-ops:receiver
done
kubectl create role approvals-read -n p15-11-approvals --verb=get --resource=configmaps
kubectl create rolebinding approvals-read -n p15-11-approvals --role=approvals-read --serviceaccount=p15-11-ops:receiver
kubectl create role approver -n p15-11-approvals --verb=create,get --resource=configmaps
kubectl create rolebinding approver -n p15-11-approvals --role=approver --user=p15-11-approver
```

<!-- gate: output -->
```text
role.rbac.authorization.k8s.io/restart-worker created
rolebinding.rbac.authorization.k8s.io/restart-worker created
role.rbac.authorization.k8s.io/reset-cache created
rolebinding.rbac.authorization.k8s.io/reset-cache created
# ...
role.rbac.authorization.k8s.io/receiver-audit created
role.rbac.authorization.k8s.io/receiver-config created
role.rbac.authorization.k8s.io/receiver-jobs created
rolebinding.rbac.authorization.k8s.io/receiver-audit created
rolebinding.rbac.authorization.k8s.io/receiver-config created
rolebinding.rbac.authorization.k8s.io/receiver-jobs created
role.rbac.authorization.k8s.io/approvals-read created
rolebinding.rbac.authorization.k8s.io/approvals-read created
role.rbac.authorization.k8s.io/approver created
rolebinding.rbac.authorization.k8s.io/approver created
```

```bash
R=system:serviceaccount:p15-11-ops
for q in "patch deployment/worker -n p15-11-app --as=$R:remediate-restart" \
         "delete deployment/worker -n p15-11-app --as=$R:remediate-restart" \
         "get secrets -n p15-11-app --as=$R:remediate-restart" \
         "delete configmap/worker-cache-index -n p15-11-app --as=$R:remediate-reset-cache" \
         "patch deployment/worker -n p15-11-app --as=$R:remediate-reset-cache" \
         "create jobs -n p15-11-ops --as=$R:receiver" \
         "delete configmap/worker-cache-index -n p15-11-app --as=$R:receiver" \
         "update configmaps -n p15-11-ops --as=$R:receiver" \
         "delete configmaps -n p15-11-ops --as=$R:receiver" \
         "create configmaps -n p15-11-approvals --as=$R:receiver" \
         "create configmaps -n p15-11-approvals --as=p15-11-approver" \
         "create jobs -n p15-11-ops --as=p15-11-approver"; do
  printf '%s: ' "$q"; kubectl auth can-i $q
done
```

<!-- gate: output -->
```text
patch deployment/worker -n p15-11-app --as=system:serviceaccount:p15-11-ops:remediate-restart: yes
delete deployment/worker -n p15-11-app --as=system:serviceaccount:p15-11-ops:remediate-restart: no
get secrets -n p15-11-app --as=system:serviceaccount:p15-11-ops:remediate-restart: no
delete configmap/worker-cache-index -n p15-11-app --as=system:serviceaccount:p15-11-ops:remediate-reset-cache: yes
patch deployment/worker -n p15-11-app --as=system:serviceaccount:p15-11-ops:remediate-reset-cache: no
create jobs -n p15-11-ops --as=system:serviceaccount:p15-11-ops:receiver: yes
delete configmap/worker-cache-index -n p15-11-app --as=system:serviceaccount:p15-11-ops:receiver: no
update configmaps -n p15-11-ops --as=system:serviceaccount:p15-11-ops:receiver: no
delete configmaps -n p15-11-ops --as=system:serviceaccount:p15-11-ops:receiver: no
create configmaps -n p15-11-approvals --as=system:serviceaccount:p15-11-ops:receiver: no
create configmaps -n p15-11-approvals --as=p15-11-approver: yes
create jobs -n p15-11-ops --as=p15-11-approver: no

check ok: the restart runbook can patch the worker and nothing else
check ok: the receiver cannot update or delete a ConfigMap
```

The receiver can create Jobs and cannot update or delete a ConfigMap, so
it cannot rewrite its own history. The approver can create an approval
and cannot start a Job.

The matrix has a gap. The `create` right on Jobs lets the receiver start
a Pod as any ServiceAccount in `p15-11-ops`, including
`remediate-reset-cache`, and nothing in RBAC stops it. The next command
shows it: the receiver starts a Job that only asks what the cache
runbook's ServiceAccount may do.

```bash
kubectl create -f - --as=system:serviceaccount:p15-11-ops:receiver <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: escalation-probe, namespace: p15-11-ops}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 60
  template:
    spec:
      restartPolicy: Never
      serviceAccountName: remediate-reset-cache
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: kubectl
          image: $KUBECTL_IMAGE
          args: [auth, can-i, delete, configmap/worker-cache-index, -n, p15-11-app]
          env: [{name: HOME, value: /tmp}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
kubectl wait -n p15-11-ops --for=condition=complete job/escalation-probe --timeout=120s >/dev/null && echo "the probe Job completed"
echo "the Pod that the receiver started, asked whether it may delete the cache: $(kubectl logs -n p15-11-ops job/escalation-probe)"
```

<!-- gate: output -->
```text
job.batch/escalation-probe created
the probe Job completed
the Pod that the receiver started, asked whether it may delete the cache: yes

check ok: the receiver cannot delete the cache itself, and a Job it creates runs as a ServiceAccount that can
```

The receiver cannot delete the cache, and a Pod it started can. So the
approval in 6i is a rule in the receiver's code, and RBAC does not
enforce it. Anyone who can edit the `receiver-code` ConfigMap, or the
`runbooks` setting in `remediation-config`, gets the destructive power
with no approval. In production, limit Jobs in the ops namespace with a
ValidatingAdmissionPolicy or a Kyverno rule that allows only the runbook
ServiceAccounts, the pinned image digest and fixed arguments
([05.07](../05-security/07-admission-control-and-policy-as-code.md)).
Put the receiver code and the runbook table behind review, and keep
`update` on ConfigMaps in that namespace away from everyone who does not
need it. The lab applies no such policy.

### 6d. The stack, and the decision function

In the lab, a queue depth of 900 fires `WorkerQueueStuck`, and 0
resolves it. Alertmanager posts the alert to the receiver with a bearer
token read from a mounted Secret file. The route repeats a firing alert
about every 60 seconds, so a page that is still firing is sent again.
The receiver runs as a Deployment, and its code comes from a ConfigMap.

```bash
kubectl create secret generic webhook-token -n p15-11-ops --from-literal=token="$TOKEN"
kubectl create configmap receiver-code -n p15-11-ops --from-file=receiver.py="$work/receiver.py"
sed -n '/^def decide/,/^class Handler/p' "$work/receiver.py" | sed '$d'
```

<!-- gate: output -->
```text
secret/webhook-token created
configmap/receiver-code created
# ...
def decide(alert, cfg):
    name, fp = alert["labels"].get("alertname", ""), alert.get("fingerprint", "")
    spec = cfg["runbooks"].get(name)
    rec = {"alertname": name, "fingerprint": fp, "mode": cfg["mode"], "runbook": spec["id"] if spec else "none"}
    if spec is None:
        rec.update(outcome="ignored", reason="no runbook for this alert")
    elif cfg["mode"] == "dry-run":
        rec.update(outcome="dry-run", reason="mode is dry-run", job=start_job(spec["id"], spec, True))
    elif cfg["mode"] != "enforce":
        rec.update(outcome="refused-kill-switch", reason="mode is %s" % cfg["mode"])
    elif last_executed(spec["id"], cfg["rateLimitSeconds"]):
        rec.update(outcome="refused-rate-limit", reason="one run per %ss for this runbook" % cfg["rateLimitSeconds"])
    else:
        state = "fresh"
        if spec["destructive"]:
            rec["approval"], rec["approvalUid"], state = approval(spec["id"], fp, cfg["approvalSeconds"])
        if state == "fresh":
            rec.update(outcome="executed", reason="guards passed", job=start_job(spec["id"], spec, False))
        elif state == "used":
            rec.update(outcome="refused-approval-used", reason="that approval already ran once")
        else:
            rec.update(outcome="refused-no-approval", reason="destructive runbook, no fresh approval")
    if rec["outcome"] in ("dry-run", "executed") and not rec.get("job"):
        rec.update(outcome="error", reason="the Job was not created")
    audit(rec)
    return rec
```

The function is short, and it is the whole policy. An unknown alert is
ignored. The mode comes next. A rate limit refuses a second run inside
its window. A destructive runbook needs a fresh approval that no earlier
run has used. Every outcome is written to the audit record before the
function returns.

The Job that `start_job` builds runs once (`backoffLimit: 0`), for at most
120 seconds (`activeDeadlineSeconds`), and is deleted 900 seconds after it
finishes (`ttlSecondsAfterFinished`); the fields are taught in
[01.07](../01-core-workloads/07-jobs-and-cronjobs.md). The audit records outlive the Jobs, which is why the record, not the Job,
is the history.

The Prometheus rules and the Alertmanager route are two ConfigMaps.
[06.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md)
explains the route timing, so only what differs is said here. The
intervals are short so that the lab takes minutes (5 seconds for scrape
and rules, `for: 5s`; use 30 seconds to a minute in production). The
`repeat_interval` is 60 seconds, so a page that is still firing arrives
again without a new event. Alertmanager's default is 4 hours
([configuration](https://prometheus.io/docs/alerting/latest/configuration/)),
and the production note at the end of the chapter says what that does to the rate limit. `send_resolved: false`
keeps the receiver from being called when an alert clears, because a
resolved alert is not a reason to run a runbook. The bearer token is read
from a file mounted from the Secret
(`http_config.authorization.credentials_file`).

```bash
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: prometheus-config, namespace: p15-11-ops}
data:
  prometheus.yml: |
    global: {scrape_interval: 5s, evaluation_interval: 5s}  # lab speed; use 30s to 1m in production
    rule_files: [/etc/prometheus/rules.yml]
    alerting:
      alertmanagers:
        - static_configs: [{targets: ["alertmanager.p15-11-ops.svc:9093"]}]
    scrape_configs:
      - job_name: worker
        fallback_scrape_protocol: PrometheusText0.0.4   # busybox httpd sends no metrics Content-Type
        static_configs: [{targets: ["worker.p15-11-app.svc:8080"]}]
  rules.yml: |
    groups:
      - name: worker
        rules:
          - alert: WorkerQueueStuck
            expr: app_queue_depth > 100
            for: 5s
            labels: {severity: page}
          - alert: WorkerCacheCorrupt
            expr: app_cache_corrupt == 1
            for: 5s
            labels: {severity: page}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: alertmanager-config, namespace: p15-11-ops}
data:
  alertmanager.yml: |
    route:
      receiver: remediation
      group_by: [alertname]
      group_wait: 2s         # lab speed
      group_interval: 5s
      repeat_interval: 60s   # a page that is still firing is sent again
    receivers:
      - name: remediation
        webhook_configs:
          - url: http://receiver.p15-11-ops.svc.cluster.local:8080/alert
            send_resolved: false
            http_config:
              authorization: {type: Bearer, credentials_file: /etc/alertmanager-secret/token}
YAML
```

<!-- gate: output -->
```text
configmap/prometheus-config created
configmap/alertmanager-config created
```

The Prometheus, Alertmanager and worker Deployments are in the script. They
carry the same baseline as the receiver below, with the images pinned by
digest, and each has its own ServiceAccount.

```bash
kubectl apply -f "$work/stack.yaml"
```

<!-- gate: output -->
```text
deployment.apps/prometheus created
deployment.apps/alertmanager created
service/alertmanager created
```

The receiver is the one workload that calls the API, so it turns token
automount on in its own Pod, and its ServiceAccount is its own. Everything
else in the baseline is as in 01.01: a numeric non-root user, the default
seccomp profile, no privilege escalation, a read-only root filesystem, every
capability dropped, requests with a memory limit, and `/tmp` from an
`emptyDir`. The code and the token are mounted read-only.

```bash
kubectl apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: receiver, namespace: p15-11-ops}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: receiver}}
  template:
    metadata: {labels: {app.kubernetes.io/name: receiver}}
    spec:
      serviceAccountName: receiver
      automountServiceAccountToken: true   # it calls the API; this ServiceAccount is its own
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: receiver
          image: docker.io/library/python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
          command: ["python", "-u", "/app/receiver.py"]
          env:
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: OPS_NAMESPACE, value: p15-11-ops}
            - {name: APPROVALS_NAMESPACE, value: p15-11-approvals}
            - {name: KUBECTL_IMAGE, value: "registry.k8s.io/kubectl:v1.37.2@sha256:fe049faa65ae483ac200009a949a68fa4c9985daea12c9cb1195c9c7965301fc"}
          ports: [{containerPort: 8080}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 24Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: code, mountPath: /app, readOnly: true}
            - {name: token, mountPath: /etc/receiver, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: code, configMap: {name: receiver-code}}
        - {name: token, secret: {secretName: webhook-token}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: receiver, namespace: p15-11-ops}
spec:
  selector: {app.kubernetes.io/name: receiver}
  ports: [{port: 8080, targetPort: 8080}]
YAML
```

<!-- gate: output -->
```text
deployment.apps/receiver created
service/receiver created
```

```bash
for d in prometheus alertmanager receiver; do kubectl rollout status deployment/$d -n p15-11-ops --timeout=240s; done
waitfor 90 'kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz' && echo "the receiver answers"
```

<!-- gate: output -->
```text
Waiting for deployment "prometheus" rollout to finish: 0 of 1 updated replicas are available...
deployment "prometheus" successfully rolled out
Waiting for deployment "alertmanager" rollout to finish: 0 of 1 updated replicas are available...
deployment "alertmanager" successfully rolled out
Waiting for deployment "receiver" rollout to finish: 0 of 1 updated replicas are available...
deployment "receiver" successfully rolled out
the receiver answers

check ok: Prometheus, Alertmanager and the receiver are available
```

### 6e. The door

The receiver starts Jobs, so its endpoint is a door. It takes a bearer
token, and it refuses a call without one. A NetworkPolicy lets only
Alertmanager reach it. The lab makes four calls. The health check answers
without a token. The next two are deliberate refusals: the alert endpoint
returns 401 without a token, and the worker Pod, in another namespace,
times out. The last call is Alertmanager with its token from the mounted
Secret, and it gets through. The kind default CNI enforced the policy
here ([00.07](../00-foundations/07-local-cluster-setup.md) says why, and
[02.06](../02-networking/06-network-policies.md) covers a CNI that does
not enforce NetworkPolicy).

```bash
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -S -q -O- --post-data='{"alerts":[]}' http://receiver.p15-11-ops.svc.cluster.local:8080/alert
kubectl exec -n p15-11-app deploy/worker -- wget -q -T 3 -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz
kubectl exec -n p15-11-ops deploy/alertmanager -- sh -c 'wget -q -O- --header "Authorization: Bearer $(cat /etc/alertmanager-secret/token)" --post-data="{\"alerts\":[]}" http://receiver.p15-11-ops.svc.cluster.local:8080/alert'
```

<!-- gate: output -->
```text
{}
# ...
  HTTP/1.0 401 Unauthorized
wget: server returned error: HTTP/1.0 401 Unauthorized
command terminated with exit code 1
# ...
wget: download timed out
command terminated with exit code 1
# ...
[]
check ok: a call with no token is refused with 401
check ok: the worker Pod cannot reach the receiver
check ok: Alertmanager can reach the receiver
```

### 6f. An alert fires, and the Job runs in dry-run mode

The `printf` command sets the queue depth to 900, and the alert fires.
The mode is `dry-run`, so the receiver writes a record and starts the
restart Job with `--dry-run=server`. The Deployment must not change.

```bash
kubectl get configmap remediation-config -n p15-11-ops -o jsonpath='mode={.data.mode}{"\n"}'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
waitfor 150 '[ "$(count outcome=dry-run)" -ge 1 ]' && echo "the receiver wrote a dry-run record"
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/api/v2/alerts | jq -r '.[] | .labels.alertname + " " + .status.state'
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=restart-worker,dry-run=true --timeout=90s >/dev/null && echo "the dry-run Job completed"
kubectl logs -n p15-11-ops -l runbook=restart-worker,dry-run=true
```

<!-- gate: output -->
```text
mode=dry-run
# ...
the receiver wrote a dry-run record
# ...
WorkerQueueStuck active
# ...
the dry-run Job completed
deployment.apps/worker patched
```

The line `deployment.apps/worker patched` is the Job's log. Here kubectl
v1.37.2 prints `patched` for a server dry-run, with no "(server dry run)"
suffix, and nothing is persisted. The output alone does not show that
nothing changed. The proof is the Job's arguments and the annotation that
stays `null`.

```bash
kubectl get cm -n p15-11-ops -l outcome=dry-run -o json | jq -r '.items[0].data.record | fromjson | del(.time, .job, .fingerprint)'
kubectl get job -n p15-11-ops -l runbook=restart-worker,dry-run=true -o json | jq -c '.items[0].spec.template.spec | {sa: .serviceAccountName, dryRunArgs: [.containers[0].args[] | select(startswith("--dry-run"))]}'
kubectl get deployment worker -n p15-11-app -o json | jq -c '.spec.template.metadata.annotations'
```

<!-- gate: output -->
```text
{
  "alertname": "WorkerQueueStuck",
  "mode": "dry-run",
  "outcome": "dry-run",
  "reason": "mode is dry-run",
  "runbook": "restart-worker"
}
{"sa":"remediate-restart","dryRunArgs":["--dry-run=server"]}
null

check ok: dry-run: the Job carries --dry-run=server, and the Deployment has no restart annotation
```

`kubectl rollout restart` has no `--dry-run` flag in this kubectl
version, so a runbook cannot dry-run it. That is why the runbook patches
the `kubectl.kubernetes.io/restartedAt` annotation itself, which is the
annotation `rollout restart` sets.

### 6g. The mode flips to enforce, and the next page runs for real

The mode becomes `enforce`. The alert is still firing, so the next
repeat page (about 60 seconds later) runs the Job for real. The
Deployment gets its restart annotation, a new Pod comes up, and the
queue depth reads 0. The alert resolves.

```bash
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"mode":"enforce"}}'
waitfor 180 '[ "$(count outcome=executed,runbook=restart-worker)" -ge 1 ]' && echo "the receiver wrote an executed record"
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=restart-worker,dry-run=false --timeout=90s >/dev/null && echo "the Job completed"
kubectl logs -n p15-11-ops -l runbook=restart-worker,dry-run=false
kubectl get job -n p15-11-ops -l runbook=restart-worker,dry-run=false -o json | jq -c '.items[0].spec.template.spec | {sa: .serviceAccountName, dryRunArgs: [.containers[0].args[] | select(startswith("--dry-run"))]}'
kubectl rollout status deployment/worker -n p15-11-app --timeout=120s
kubectl get deployment worker -n p15-11-app -o json | jq -c '.spec.template.metadata.annotations | keys'
waitfor 90 '[ "$(kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/api/v2/alerts | jq length)" = 0 ]' && echo "the alert resolved: the new Pod reports a queue depth of 0"
```

<!-- gate: output -->
```text
configmap/remediation-config patched
# ...
the receiver wrote an executed record
the Job completed
deployment.apps/worker patched
{"sa":"remediate-restart","dryRunArgs":[]}
# ...
deployment "worker" successfully rolled out
["kubectl.kubernetes.io/restartedAt"]
# ...
the alert resolved: the new Pod reports a queue depth of 0

check ok: enforce: the Deployment carries a restart annotation and one real Job ran
```

The first command sets the mode to `enforce`. 6j sets it to `off` with
the same command.

### 6h. The alert fires again, and the rate limit refuses a second run

The lab sets the queue depth to 900 again, so the alert fires after the
restart. The receiver refuses a second real run inside the 600-second
window. The record says why, and only one real Job exists. The refusal
shows up here because the lab's `repeat_interval` is 60 seconds, so the
repeat page lands inside the window. The production notes say how to
choose the window for a real route.

```bash
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-rate-limit)" -ge 1 ]' && echo "the receiver wrote a refused-rate-limit record"
kubectl get cm -n p15-11-ops -l outcome=refused-rate-limit -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
echo "real restart Jobs so far: $(kubectl get jobs -n p15-11-ops -l runbook=restart-worker,dry-run=false --no-headers | wc -l | tr -d ' ')"
```

<!-- gate: output -->
```text
the receiver wrote a refused-rate-limit record
# ...
{
  "alertname": "WorkerQueueStuck",
  "mode": "enforce",
  "outcome": "refused-rate-limit",
  "reason": "one run per 600s for this runbook",
  "runbook": "restart-worker"
}
real restart Jobs so far: 1

check ok: the rate limit refused a second run and no second real Job exists
```

### 6i. A destructive runbook waits for a human

`reset-cache` deletes a ConfigMap, so it is destructive. The receiver
refuses it without a fresh approval, and the record names the approval
it was looking for. The lab then has the receiver try to approve its own
run. That step is a deliberate refusal: RBAC denies it, and that is the
control working. The approver, named with
`--as`, creates the approval in the approvals namespace, and the next
page runs the Job. In the lab, `--as` stands in for a person who signs in
as the approver: the lab user is cluster-admin and holds the `impersonate`
verb ([05.01](../05-security/01-authn-authz-rbac.md) teaches `--as`). In
production the approver holds their own credential, and the receiver must
not hold `impersonate`. The ConfigMap is gone afterwards. An approval is good
for one run: the executed record carries the approval's uid, and a later
page that finds the same approval is refused. The last step shows that.

```bash
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 0\napp_cache_corrupt 1\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-no-approval)" -ge 1 ]' && echo "the receiver refused: no approval"
kubectl get cm -n p15-11-ops -l outcome=refused-no-approval -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint, .approvalUid)'
kubectl get configmap worker-cache-index -n p15-11-app -o name
kubectl create configmap "$APPROVAL" -n p15-11-approvals --from-literal=runbook=reset-cache --as=system:serviceaccount:p15-11-ops:receiver
kubectl create configmap "$APPROVAL" -n p15-11-approvals --from-literal=runbook=reset-cache \
  --from-literal=reason="index confirmed corrupt by the on-call, rebuild is acceptable" --as=p15-11-approver
waitfor 180 '[ "$(count outcome=executed,runbook=reset-cache)" -ge 1 ]' && echo "the receiver wrote an executed record for reset-cache"
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=reset-cache,dry-run=false --timeout=90s >/dev/null && echo "the Job completed"
kubectl logs -n p15-11-ops -l runbook=reset-cache,dry-run=false
kubectl get cm -n p15-11-ops -l outcome=executed,runbook=reset-cache -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint, .job)'
kubectl get configmap worker-cache-index -n p15-11-app
```

<!-- gate: output -->
```text
the receiver refused: no approval
# ...
{
  "alertname": "WorkerCacheCorrupt",
  "approval": "approve-reset-cache-252e7239ffd47cc4",
  "mode": "enforce",
  "outcome": "refused-no-approval",
  "reason": "destructive runbook, no fresh approval",
  "runbook": "reset-cache"
}
configmap/worker-cache-index
# ...
error: failed to create configmap: configmaps is forbidden: User "system:serviceaccount:p15-11-ops:receiver" cannot create resource "configmaps" in API group "" in the namespace "p15-11-approvals"
# ...
configmap/approve-reset-cache-252e7239ffd47cc4 created
# ...
the receiver wrote an executed record for reset-cache
# ...
the Job completed
# ...
configmap "worker-cache-index" deleted from p15-11-app namespace
# ...
{
  "alertname": "WorkerCacheCorrupt",
  "approval": "approve-reset-cache-252e7239ffd47cc4",
  "approvalUid": "a58d7330-ec6d-49c9-826d-887dcc56dd24",
  "mode": "enforce",
  "outcome": "executed",
  "reason": "guards passed",
  "runbook": "reset-cache"
}
Error from server (NotFound): configmaps "worker-cache-index" not found

check ok: the destructive run was refused first, ran after the approval, and the index is gone
```

The next block sends another page on the same approval. The approval is
still inside its 900-second window, and the lab sets the rate limit to 5
seconds for this step, which stands in for the 10 minutes passing. Without
the one-run rule, that page would run the destructive Job again with no new
human decision. The receiver refuses it, and the executed record and the
refusal carry the same uid.

```bash
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"rateLimitSeconds":"5"}}'
waitfor 180 '[ "$(count outcome=refused-approval-used)" -ge 1 ]' && echo "the receiver refused: the approval was already used"
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"rateLimitSeconds":"600"}}'
kubectl get cm -n p15-11-ops -l outcome=refused-approval-used -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
echo "real reset-cache Jobs: $(kubectl get jobs -n p15-11-ops -l runbook=reset-cache,dry-run=false --no-headers | wc -l | tr -d ' ')"
```

<!-- gate: output -->
```text
configmap/remediation-config patched
the receiver refused: the approval was already used
configmap/remediation-config patched
# ...
{
  "alertname": "WorkerCacheCorrupt",
  "approval": "approve-reset-cache-252e7239ffd47cc4",
  "approvalUid": "a58d7330-ec6d-49c9-826d-887dcc56dd24",
  "mode": "enforce",
  "outcome": "refused-approval-used",
  "reason": "that approval already ran once",
  "runbook": "reset-cache"
}
real reset-cache Jobs: 1

check ok: an approval is good for one run: the second page was refused and no second reset-cache Job exists
```

A used approval stays in the approvals namespace. The approver may create
and get ConfigMaps but not delete them, so it cannot create the same name
again. Before the next run of the same alert, someone who may delete there
removes the used approval, or the approver Role gets `delete`. The next
approval then has a new uid.

The approval object holds the runbook and a reason. It does not hold
who created it. The author is in the API server audit log, which
[15.09](09-hotfix-workflow-and-breakglass.md) shows how to build. This
section does not run that step.

`$APPROVAL` holds the approval's name, the one the record shows in its
`approval` field. `--as` makes each call as the named identity: first
the receiver, then the approver.

### 6j. The kill switch

Setting the mode to `off` refuses the next page, and it runs no Job.

```bash
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"mode":"off"}}'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-kill-switch)" -ge 1 ]' && echo "the receiver wrote a refused-kill-switch record"
kubectl get cm -n p15-11-ops -l outcome=refused-kill-switch -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
```

<!-- gate: output -->
```text
configmap/remediation-config patched
the receiver wrote a refused-kill-switch record
# ...
{
  "alertname": "WorkerQueueStuck",
  "mode": "off",
  "outcome": "refused-kill-switch",
  "reason": "mode is off",
  "runbook": "restart-worker"
}

check ok: with the mode off the page was refused
```

### 6k. The audit record cannot be edited

Every outcome is a ConfigMap with `immutable: true`, which
[03.01](../03-config-and-storage/01-configmaps.md) (step 6) teaches.
The list below is every outcome the run produced, in time order. The edit
that follows it is a deliberate attempt, and the API server refuses it.

```bash
kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit -o json |
  jq -r '.items | sort_by(.data.record | fromjson | .time) | .[] | .data.record | fromjson | .alertname + "  " + .mode + "  " + .outcome'
kubectl patch configmap "$A" -n p15-11-ops --type merge -p '{"data":{"record":"{}"}}'
```

<!-- gate: output -->
```text
WorkerQueueStuck  dry-run  dry-run
WorkerQueueStuck  enforce  executed
WorkerQueueStuck  enforce  refused-rate-limit
WorkerCacheCorrupt  enforce  refused-no-approval
WorkerCacheCorrupt  enforce  executed
WorkerCacheCorrupt  enforce  refused-approval-used
WorkerQueueStuck  off  refused-kill-switch
# ...
The ConfigMap "audit-20261218-160643-07c9" is invalid: data: Forbidden: field is immutable when `immutable` is set

check ok: an audit record cannot be edited
```

Immutable stops an edit. It does not stop a delete: anyone who holds
`delete` on ConfigMaps in the ops namespace can remove a record and
create another. The receiver has no `delete` (6c), and the same rule
applies to people, so keep that verb away from everyone who does not need
it.

### 6l. Toil, counted from the record

The record answers the question that the "we'll automate that later"
trap leaves open: which alert pages most, and how often the automation
ran. The first command groups the records by alert and outcome. The last
asks Prometheus how many episodes each alert had in the last hour, where
an episode is one run of the alert being active.

```bash
kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit -o json |
  jq -r '[.items[].data.record | fromjson] | group_by(.alertname + " " + .outcome)[] | "\(.[0].alertname) \(.[0].outcome) \(length)"'
kubectl logs -n p15-11-ops deploy/receiver | grep '"posted"' | sort | uniq -c
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/metrics | grep -E '^alertmanager_notification(s|_requests)(_failed)?_total\{integration="webhook"' | grep -v ' 0$'
echo "audit records: $(kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit --no-headers | wc -l | tr -d ' ')"
E=$(kubectl get cm -n p15-11-ops -l outcome=executed --no-headers | wc -l | tr -d ' ')
echo "runs by the automation: $E; minutes saved at 10 minutes a manual run (an assumption, not a measurement): $((E * 10))"
Q='sum by (alertname) (changes(ALERTS_FOR_STATE[1h]) + 1)'
kubectl exec -n p15-11-ops deploy/prometheus -- wget -q -O- "http://localhost:9090/api/v1/query?query=$(jq -rn --arg q "$Q" '$q | @uri')" |
  jq -r '.data.result[] | "\(.metric.alertname) episodes: \(.value[1])"'
```

<!-- gate: output -->
```text
WorkerCacheCorrupt executed 1
WorkerCacheCorrupt refused-approval-used 1
WorkerCacheCorrupt refused-no-approval 1
WorkerQueueStuck dry-run 1
WorkerQueueStuck executed 1
WorkerQueueStuck refused-kill-switch 1
WorkerQueueStuck refused-rate-limit 1
# ...
      7 {"posted": {"status": "firing", "alerts": 1, "firing": 1}}
      1 {"posted": {"status": null, "alerts": 0, "firing": 0}}
alertmanager_notification_requests_total{integration="webhook"} 7
alertmanager_notifications_total{integration="webhook"} 10
audit records: 7
runs by the automation: 2; minutes saved at 10 minutes a manual run (an assumption, not a measurement): 20
# ...
WorkerQueueStuck episodes: 3
WorkerCacheCorrupt episodes: 1

check ok: Prometheus counts episodes per alert from ALERTS_FOR_STATE
check ok: every webhook request Alertmanager made reached the receiver, and none failed
```

Four things in that output need care. Alertmanager counted seven webhook
requests, and the receiver logged seven posts that carry the firing
alert. The eighth post, with no alerts, is the lab's own check from 6e.
The `alertmanager_notifications_total` counter reads 10 for the same run.
Its help text counts attempted notifications, and the request counter is
the one that matches the posts. This run did not establish why the two
differ. The 20 minutes is arithmetic on an assumed 10 minutes per manual
run. The lab measured none of it. Fourth, pages are not episodes:
`WorkerQueueStuck` has four records and three episodes, because the first
episode was paged twice, once for the dry-run and once for the repeat
that ran for real.

In production the same counts come from Prometheus, and the 10 minutes
should come from the team's own timing. The query above works on any
window: `ALERTS_FOR_STATE` has one series per alert, and its value is the
time the alert became active
([source](https://github.com/prometheus/prometheus/blob/v3.17.0/rules/alerting.go)),
so each new episode has a new value, and `changes(...) + 1` counts the
episodes. Change `[1h]` to `[90d]` for a quarter. One limit applies: Prometheus
writes `ALERTS_FOR_STATE` for an alert in the pending state too, not only
once it fires (`rules/alerting.go` emits it for every active alert).
The lab's `for: 5s` is one evaluation interval, so no pending run in the
lab ends without a page. With a realistic `for: 5m`, every pending run
that clears before 5 minutes adds an episode that never paged anyone, and
a flapping alert that never pages would rank above a real one. To count
only the episodes that fired, keep the series that have a matching
`firing` sample:
`sum by (alertname) (changes((ALERTS_FOR_STATE and ignoring(alertstate) ALERTS{alertstate="firing"})[90d:1m]) + 1)`.
That form was not run here: test it before you rank anything with it. The lab ran only the
one-hour form, and the 90-day form was not run. Pages sent come from
`increase(alertmanager_notification_requests_total[90d])`, also untested
here. That counter has an `integration` label and no alert name, so it
counts a page total, not pages per alert. Two cautions apply. An alert
count is not a page count: Alertmanager groups alerts into one
notification, and inhibition, silences and `repeat_interval` change what
reaches a person. Use episodes to rank alerts and the notification
counter to size the page load, and do not mix them. And Prometheus keeps
15 days of data by default
([storage](https://prometheus.io/docs/prometheus/latest/storage/)), and
the lab sets one hour. A quarter needs a longer
`--storage.tsdb.retention.time` or long-term storage
([06.08](../06-production-readiness/08-platform-alerting-and-prometheus-at-scale.md)
covers running more than one Prometheus).

### 6m. The RBAC an AI triage agent would get

The lab runs no model. This step gives a triage identity the access an
agent would need to read a broken rollout. The Role lets it read Pods,
their logs, events, Services, Deployments and ReplicaSets. The identity
gets no Secret, no exec and no write verb. A triage agent is useful for
summarising events and logs, and for noticing that a rollout started
just before the alert. A human decides anything that the runbook table
marks destructive, and any change at all. Pod logs and events are
untrusted text that an agent reads, and the text may carry instructions
or a secret that an app printed. Keep the agent's output advisory, such
as a comment on the incident, and never an input to the receiver's
`decide`. MCP server controls are in
[12.10](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md).

```bash
kubectl create serviceaccount triage -n p15-11-app
kubectl patch serviceaccount triage -n p15-11-app -p '{"automountServiceAccountToken": false}'
kubectl create role triage-read-only -n p15-11-app --verb=get,list,watch \
  --resource=pods,pods/log,events,services,deployments.apps,replicasets.apps
kubectl create rolebinding triage-read-only -n p15-11-app --role=triage-read-only --serviceaccount=p15-11-app:triage
T=system:serviceaccount:p15-11-app:triage
for q in "get pods" "get pods/log" "list events" "get deployments" "get secrets" "get configmaps" "create pods/exec" "delete pods" "patch deployments"; do
  printf '%s: ' "$q"; kubectl auth can-i $q -n p15-11-app --as=$T
done
```

<!-- gate: output -->
```text
serviceaccount/triage created
serviceaccount/triage patched
role.rbac.authorization.k8s.io/triage-read-only created
rolebinding.rbac.authorization.k8s.io/triage-read-only created
# ...
get pods: yes
get pods/log: yes
list events: yes
get deployments: yes
get secrets: no
get configmaps: no
create pods/exec: no
delete pods: no
patch deployments: no

check ok: the triage identity reads Pods and logs, and reads no Secret, runs no exec, changes nothing
```

### 6n. The footprint

The node container held 523 MiB before the lab and about 704 MiB with it,
so the lab adds 181 MiB. The two `some` and `full` lines are the
runner host's memory pressure (`/proc/pressure/memory`), which exists
only on Linux and is not part of the lab's footprint. The Pods use 33 MiB
for Prometheus, 14 for Alertmanager, 15 for the receiver and 2 for the
worker.

```bash
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
for p in "p15-11-ops prometheus" "p15-11-ops alertmanager" "p15-11-ops receiver" "p15-11-app worker"; do
  set -- $p
  kubectl exec -n $1 deploy/$2 -- cat /sys/fs/cgroup/memory.current | awk -v n="$2" '{printf "%s: %.0f MiB\n", n, $1 / 1048576}'
done
```

<!-- gate: output -->
```text
node container: 704.2MiB / 15.61GiB memory, 10.92% cpu
some avg10=0.00 avg60=0.00 avg300=0.00 total=6
full avg10=0.00 avg60=0.00 avg300=0.00 total=6
# ...
prometheus: 33 MiB
alertmanager: 14 MiB
receiver: 15 MiB
worker: 2 MiB
```

### 6o. Teardown

Deleting the three namespaces removes everything the lab created. The
kind node itself stays.

```bash
kubectl delete namespace p15-11-ops p15-11-app p15-11-approvals --wait=true
kubectl get ns --no-headers | grep -c '^p15-11-'
```

<!-- gate: output -->
```text
namespace "p15-11-ops" deleted
namespace "p15-11-app" deleted
namespace "p15-11-approvals" deleted
0
# ...
## done: 17 checks passed, 0 failed
```

### Cited, not run (steps 6a to 6o)

The lab did not run the items below. Each names the source the chapter
relies on.

- **Argo Events, the install and a Sensor.** Not run, because with a NATS
  or JetStream bus the default EventBus is 3 replicas and the whole install
  is 6 Pods (4 with a one-replica JetStream bus, which gives up high
  availability; the native NATS Streaming bus cannot go below 3). The sources are the [EventBus
  page](https://argoproj.github.io/argo-events/eventbus/eventbus/), the
  [JetStream
  page](https://github.com/argoproj/argo-events/blob/master/docs/eventbus/jetstream.md)
  (3 replicas in its example; it says the NATS Streaming bus reached end of life in June
  2023) and the [Kafka
  page](https://github.com/argoproj/argo-events/blob/master/docs/eventbus/kafka.md)
  (the Kafka cluster is managed separately).
  A Sensor trigger has a `rateLimit`, and
  [13.08](../13-grand-capstone-bookstore-platform/08-real-ml-loop-training-registry-serving-drift.md)
  shows the drift Sensor with it. The dry-run mode, the kill switch, the
  approval and the audit record are not Sensor fields: they would have to
  be built into whatever the trigger starts, and this lab did not build
  them.
- **A model-driven triage agent.** The lab only scopes the RBAC (6m). No
  model ran. Log and event text is untrusted input to an agent, and the
  agent's output stays advice.
  [12.10](../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md)
  covers agent and MCP server controls.
- **A multi-week toil burn-down from real alert history.** 6l counts one
  run, and the lab's Prometheus holds one hour. The 90-day query in 6l and
  the notification counter over 90 days were not run. The [alerting rules
  page](https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/)
  describes the `ALERTS` series.
- **Who approved, from the API server audit log.** The lab approves through
  RBAC only (6i), and the approval object holds no author.
  [15.09](09-hotfix-workflow-and-breakglass.md) builds the audit log.
- **Alertmanager high availability.** The lab ran one replica with
  clustering off. How an HA cluster handles duplicate alerts was not tried.

## How it works under the hood

### Why the four cadences (and not three, or five)

We considered alternative cadences (everything monthly; everything
weekly; ad-hoc-as-needed). Each of the four follows how fast its
signal changes:

- **Cost requires weekly review** because cost surprises compound.
  An overrun caught in week 1 has had less time to grow than the same
  overrun caught in week 4, and the gap widens with each unnoticed week.
  The compounding forces weekly cadence.
- **Capacity requires biweekly review** because Karpenter handles
  the day-to-day; the human review is about pool inventory, which
  changes on the scale of weeks, not days. Biweekly is the
  sweet spot: frequent enough to catch creeping utilization
  trends; infrequent enough to not be busywork.
- **On-call review must be weekly** because the on-call rotation
  itself is weekly. The Friday-afternoon review aligns with the
  Monday handoff; the outgoing primary's observations feed the
  incoming primary's prep.
- **Postmortems require monthly review** because the
  individual-postmortem review happens during the 5-day publication
  window (chapter 15.10); the cross-postmortem pattern review needs
  enough data to see patterns. Monthly is the right cadence: you
  have a few postmortems to look at; patterns are visible; the
  decision-makers can stay engaged.

The 90-day check-in is the strategic layer above all four. Quarterly
is the cadence of business planning; the cluster-shape review feeds
into the next quarter's roadmap.

### Why the "no one owns ops" anti-pattern is so common

The classic platform-team failure: ops work is everyone's job, so it's
no one's job. The platform-lead is heads-down on a feature; the
engineers are heads-down on their own features; the Monday cost
review slips, then the biweekly capacity review slips, then the
monthly postmortem review slips. Three months later, the team
realizes the cluster has been at 92 % utilization for the last 6
weeks and the bill is up 35 %.

The defence is **named owners per cadence point**. The platform
lead owns the Monday cost review AND the monthly postmortem review.
The on-call primary owns the Friday on-call review. The eng-on-deck
owns the biweekly capacity review. Owner == name on a calendar
invite == accountability for showing up + producing the artefact.

The owner discipline isn't bureaucracy; it's **clarity of
responsibility**. If you don't know who owns it, no one does. If
you know who owns it AND they have a calendar invite, the work
happens.

### The "we'll automate that later" trap

The trap: every cadence review produces an action item ("automate
this step"), the action item gets filed, the action item never
ships because the team is busy doing the cadence reviews. The
cadence becomes its own treadmill; the toil never reduces; the
40/60 ratio drifts toward 60/40.

The defence: **the toil-reduction sprint**. Every quarter, the
platform team takes 2 weeks of dedicated time to automate the
highest-volume toil sources. The toil-reduction sprint is in the
team's quarterly OKRs; the sprint is protected from new feature
work. The sprint produces measurable reductions in cadence-review
time + page volume.

The toil-reduction sprint has a discipline of its own:
- Pick the 1-3 highest-volume toil sources from the last quarter
  (for paged toil, episodes per alert from the alert history times the
  minutes a manual run takes; for the rest, engineer-hours).
- Estimate the automation cost (engineer-hours).
- Pick the highest-ratio improvement (time-saved / time-to-build).
- Ship in the sprint.
- Measure the improvement in the next quarter's toil ratio.

Count episodes per alert from the record, as in
[What to automate first, and what never to](#what-to-automate-first-and-what-never-to).

Teams that don't budget toil-reduction sprints find their toil
ratio trends in the wrong direction over time. Teams that do find
the ratio steady or improving.

### What to automate first, and what never to

Choose the first automation from the record, not from annoyance. Count
episodes per alert over a quarter, as 6l does (count only the episodes that
fired if your `for` is more than a minute or two), and start with the
alert that pages most often and whose fix is the same every time. The count
sets the order. How annoying an alert feels does not.

An automation runs without a person only when it has five properties.
It has a dry-run mode, which runs for a full on-call rotation before
enforce. It has a rate limit. It has an identity scoped to one runbook
(6c). It writes an audit record that it cannot edit (6k). It has a kill
switch (6j). A destructive action needs a sixth property: a human
approval, given under an identity that the receiver's own ServiceAccount
does not hold, and good for one run (6i). RBAC alone does not make that
gate hold. The receiver can start a Pod as the runbook's ServiceAccount
(6c), so the gate is also a rule in the receiver's code, and an admission
policy has to keep the receiver to the Jobs the config names.

Treat a repeat page as the signal. When the same alert fires again after
a successful run, the rate limit refuses the next run (6h), and the
record says so. A refusal is a cue to find the cause, and the repeats
are toil that the quarterly sprint should remove. The refusal appears
only if the repeat arrives inside the rate-limit window, so set the
window from the alert's `repeat_interval` (see the production notes).
Never automate a fix
whose cause nobody has found. The automation then hides the symptom, and
the repeat page is the only evidence left.

The SRE book's definition of toil, in Further reading, decides what
counts. Toil is repetitive work, so a page that happens once is not
toil.

### Why we don't run Cluster Autoscaler alongside Karpenter

The two systems overlap functionally: both provision nodes when
pods are unschedulable; both consolidate when load drops. Running
both creates several failure modes:

- **Double-provisioning.** Both systems see the unschedulable
  pods; both try to add capacity; you get 2x the capacity you
  needed.
- **Reconciliation conflict.** CA's view of "expected ASG size"
  diverges from Karpenter's view of "current node inventory"; CA
  scales the ASG up to match its expected size; Karpenter
  consolidates and removes the nodes; the ASG hits its scaling
  cooldown and the cluster oscillates.
- **Operational complexity.** Two configuration surfaces; two
  dashboards; two sets of alerts; two upgrade cadences.

The right call is to use **one**: for the bookstore platform v2,
it's Karpenter (because of the bin-packing efficiency and the
node-class flexibility). The transition from CA to Karpenter is a
weeks-long migration during which both might run; past the
migration, one of them goes away.

The "Karpenter for new pools, CA for legacy ASGs during migration"
pattern is acceptable for the migration window. Past the migration,
**delete the Cluster Autoscaler deployment**. Don't leave it
running "just in case"; it isn't earning its operational cost.

## Production notes

> **In production:** **The "no one owns ops" anti-pattern is the
> single most common failure of a maturing platform team.** Ops
> work is unglamorous; nobody volunteers; the team's calendar
> fills with feature work; the cadence slips. Three months later,
> the team realizes the cost is up 35 %, the cluster is
> over-utilized, three postmortems' action items haven't shipped,
> and the on-call is paged 12 times per shift.
>
> The defence: **the platform team must claim ops as an
> identity**. Not "we ship features and also do some ops"; rather
> "we run a production system and ship features that make it
> easier to run." The cadence reviews are part of the job
> description; not a side activity. The platform-lead's calendar
> blocks Monday morning + the first Tuesday + every Friday
> afternoon: these slots are sacred.
>
> The cultural shift takes 90 days. By the end of the first
> quarter, the team should be able to point at the cadence
> reviews and say "these are how we run the platform"; if they
> can't, the platform team hasn't claimed ops.

> **In production:** **The "we'll automate that later" trap is
> the slow-motion version of the previous one.** Every Monday
> cost review produces an action item ("automate the
> reconciliation between OpenCost and AWS Cost Explorer"); the
> action item gets filed; the action item gets prioritized below
> the next feature; six months later, the manual reconciliation
> still costs the platform lead 3 hours every Monday morning.
>
> The defence: **the quarterly toil-reduction sprint**. Two
> weeks of dedicated time, protected from feature work, focused
> on automating the highest-volume toil. The sprint is in the
> quarterly OKRs; the sprint has measurable outputs (X
> engineer-hours per week saved); the sprint's payoff is visible
> in the next quarter's toil ratio.
>
> Teams that don't budget this sprint find their toil ratio
> trends toward 60/40 over 12 months. Teams that do find the
> ratio steady or improving.

> **In production:** **The 40/60 ops-vs-feature balance is the
> right target for a maturing platform; deviation in either
> direction is a signal.** Over 60 % toil = something is broken in
> the platform; the toil itself is a feature gap. Under 20 % toil
> = the team is either ignoring ops (it'll catch up) or running a
> very mature platform (rare; verify).
>
> The split is a share of the team's hours, measured as section 6
> describes. In a small team each cadence point falls on fewer people, so a missed one is
> felt sooner. Below 3 engineers, the team does ops ad hoc and the cadence
> collapses into "we'll meet when something breaks."

> **In production:** **Cost reviews catch the budget surprises
> that the AWS Budgets alert won't.** AWS Budgets fires when
> you've already overspent; the Monday cost review catches the
> trend BEFORE the threshold breach. A 20 % week-over-week delta
> caught Monday morning is a 30-minute investigation; the same
> delta caught at month-end is a 4-hour root-cause hunt to
> figure out which week the spend ramped.
>
> The cost review's value is the FREQUENCY, not the depth. A
> shallow review every week beats a deep review every quarter.
> The reviewer doesn't need to find the root cause Monday morning;
> the reviewer just needs to NOTICE the delta and file an action
> item for the engineer-on-deck to investigate during the week.

> **In production:** **The 90-day check-in is the moment to ask
> "do we still have the right cluster shape?"** Every 90 days,
> the platform lead opens the cluster's metadata + the cost
> picture + the workload inventory and asks: do these still match
> what we have, or has the cluster drifted? Common findings:
>
> - We're running on m6i.large; a newer generation may cost less per
>   vCPU. Check the current price list before a migration.
> - We have 6 NodePools; 2 of them have been at <20 % utilization
>   for 60 days. Merge or delete.
> - We're single-region; the business growth means single-region
>   is no longer acceptable. Plan multi-region rollout (Part 14
>   ch.11).
> - We're on a Kubernetes version whose standard support is close to
>   ending. Plan the upgrade one minor version at a time, before the
>   end date. The EKS release calendar lists the dates:
>   <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html>
>
> The 90-day check-in is the strategic moment; the weekly /
> biweekly / monthly cadences are the tactical moments. Both are
> required.

> **In production:** **The cadence reviews are NOT meetings; they
> are reviews with an artefact.** A meeting without an artefact
> evaporates after it ends; an artefact (the Slack message; the
> markdown doc; the GitHub PR) persists, gets searched, gets
> referenced. The Monday cost review is a Slack message. The
> biweekly capacity review is a doc + PRs. The Friday on-call
> review is part of the handoff doc. The monthly postmortem
> review is a doc + an updated GitHub Project board. The 90-day
> check-in is a doc + a quarterly roadmap.
>
> If a review produces no artefact, it didn't happen. The most
> common reason a cadence atrophies: the meetings still happen
> but no one writes the doc; the discipline silently dies; six
> months later the team realizes "we used to do that."

> **In production:** The receiver in the
> [guarded remediation section](#alert-driven-remediation-with-guard-rails-kind)
> is a pattern, not a product. If the team runs Argo Events or another
> event-driven tool, use it, and keep the six properties from
> [What to automate first](#what-to-automate-first-and-what-never-to):
> dry-run first, a rate limit, one identity per runbook, an audit record
> nobody can edit, a kill switch, and a human approval for destructive
> steps. Run dry-run for a full on-call rotation before enforce. Alert on
> the automation itself: a refused or errored record is a page for a
> human. Keep the mode ConfigMap behind the same review as the runbook
> table, because a mode change changes what runs. The approval is only as
> good as who can create it. If one person can create the approval and
> also trigger the runbook, the approval is one person's click. An
> approval is good for one run, so a second run needs a new approval
> object. The receiver may start a Pod as any ServiceAccount in its
> namespace (6c), so limit Jobs there with an admission policy
> ([05.07](../05-security/07-admission-control-and-policy-as-code.md)),
> and keep the receiver code and the runbook table behind review.
>
> Choose the rate limit from the route, not from the lab. The lab has a
> 600-second limit and a 60-second `repeat_interval`, so a repeat page
> falls inside the window and is refused (6h). Alertmanager's default
> `repeat_interval` is 4 hours. With that default and a 600-second limit,
> the repeat page arrives after the window and runs the fix again. Set
> `rateLimitSeconds` to cover several repeat intervals of the alert, or
> count repeats from the audit record and page a human at the second one,
> instead of relying on a refusal. The limit and the approval check also
> assume one receiver replica that handles one request at a time
> (`replicas: 1` and a plain `HTTPServer`), because each reads the audit
> list and then acts, and two requests at once can both pass. More
> replicas need a lock or a Lease, or a Job name built from the runbook
> and the current window, so that a duplicate create fails.

## What's next

Chapter 15.12 (capstone: first 90 days) is the Part 15 capstone:
how a team graduates from "the cluster works" to "we own the
platform." The capstone synthesizes the 12 chapters into a
structured 90-day onboarding plan for a team taking over a
production EKS platform, incorporating the cadence from this
chapter as the operational rhythm the team adopts.

## Quick Reference

```bash
# WEEKLY MONDAY — cost review (30 min, platform lead)
cp docs/cost-reviews/template.md docs/cost-reviews/$(date -u +%Y-%m-%d).md
open https://grafana.bookstore-platform.example.com/d/opencost
open https://console.aws.amazon.com/cost-management/home
$EDITOR docs/cost-reviews/$(date -u +%Y-%m-%d).md  # fill in
# Post to #platform-finops Slack

# BIWEEKLY FRIDAY — capacity review (45 min, eng-on-deck)
kubectl get nodepool -o yaml > docs/capacity-reviews/$(date -u +%Y-%m-%d)-nodepools.yaml
# PROM_URL is your Prometheus HTTP endpoint. Karpenter disruption decisions,
# 14 days, by NodePool and reason (section 2 explains the query):
curl -sG "$PROM_URL/api/v1/query" \
  --data-urlencode 'query=sum by (nodepool, decision, reason) (increase(karpenter_voluntary_disruption_decisions_by_nodepool_total[14d]))' \
  > docs/capacity-reviews/$(date -u +%Y-%m-%d)-karpenter.json
$EDITOR docs/capacity-reviews/$(date -u +%Y-%m-%d).md  # write doc + decisions

# WEEKLY FRIDAY — on-call review (30 min, outgoing primary)
# Walk PagerDuty incidents from last 7 days
# Add findings to the handoff doc
$EDITOR docs/handoffs/$(date -u +%Y-%m-%d).md

# MONTHLY FIRST TUESDAY — postmortem review (60 min, platform lead)
# GNU date: date -u -d '1 month ago' +%Y-%m  |  macOS: date -u -v-1m +%Y-%m
ls docs/postmortems/INC-$(date -u -d '1 month ago' +%Y-%m)-*.md
# Walk each; check action-item closure; identify recurring patterns
$EDITOR docs/platform-health/$(date -u +%Y-%m).md

# QUARTERLY — 90-day check-in (3 hours, platform lead)
# Portable quarter: $(( (10#$(date -u +%m) - 1) / 3 + 1 ))
$EDITOR docs/cluster-shape/$(date -u +%Y)-Q$(( (10#$(date -u +%m) - 1) / 3 + 1 )).md

# SCALING DECISIONS (from capacity review)
# Bump pool limits, or add a NodePool (both in karpenter-pools.tf)
$EDITOR examples/bookstore-platform/terraform/karpenter-pools.tf
# Bump system-node-group
$EDITOR examples/bookstore-platform/terraform/eks.tf
```

Minimal cadence-doc skeletons:

```markdown
# Cost review — Week of YYYY-MM-DD
- Total spend: $<X> (delta: <PCT>%)
- Top 5 tenants: <list>
- Surprises (>20% deltas): <list>
- Action items: <list with owners>
```

```markdown
# Capacity review — YYYY-MM-DD
- NodePool inventory:
  | Pool | utilization | decision |
- System-node-group: <status>
- Decisions made: <list of PRs>
```

```markdown
# Postmortem review — YYYY-MM
- Postmortems published: <count>
- Action-item closure rate: <PCT>%
- Recurring patterns: <list>
- Strategic action items: <list>
```

```markdown
# 90-day cluster-shape check-in — YYYY-QN
- Kubernetes version + support status
- Instance family choices (still right?)
- NodePool inventory (any dormant?)
- Region spread (single? multi?)
- CRD / Ingress / StorageClass inventory
- Roadmap items for next quarter
```

**Can the identity do its one job, and nothing more?** Run the `can-i`
check from 6m, and read the `no` lines as the verbs the identity must
not have.

```bash
T=system:serviceaccount:p15-11-app:triage
for q in "get pods" "get pods/log" "list events" "get deployments" "get secrets" "get configmaps" "create pods/exec" "delete pods" "patch deployments"; do
  printf '%s: ' "$q"; kubectl auth can-i $q -n p15-11-app --as=$T
done
```

**Mode.** Set `enforce` to run the next page for real. The same command
sets `dry-run` or `off`, the kill switch.

```bash
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"mode":"enforce"}}'
```

**Approve a destructive run.** The approver creates the approval, and
the receiver never does. An approval is good for one run.

```bash
kubectl create configmap "$APPROVAL" -n p15-11-approvals --from-literal=runbook=reset-cache \
  --from-literal=reason="index confirmed corrupt by the on-call, rebuild is acceptable" --as=p15-11-approver
```

**Audit, by alert and outcome.** The records are immutable, so this
query is the one to trust.

```bash
kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit -o json |
  jq -r '[.items[].data.record | fromjson] | group_by(.alertname + " " + .outcome)[] | "\(.[0].alertname) \(.[0].outcome) \(length)"'
```

Day-to-day ops checklist (the cadence is healthy when all seven are yes):

- [ ] Monday cost review runs every week + posts to Slack.
- [ ] Biweekly capacity review produces a doc + Terraform PRs.
- [ ] Weekly on-call review feeds the handoff doc.
- [ ] Monthly postmortem review measures action-item closure rate
      (>80 % target).
- [ ] 90-day cluster-shape check-in produces a quarterly roadmap.
- [ ] Toil-vs-feature ratio measured and at 40/60 (mature) or
      60/40 (greenfield); deviations addressed via toil-reduction
      sprints.
- [ ] Every remediation runs dry-run for a rotation, has a rate limit,
      an audit record and a kill switch.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **What does the chapter call the "no one owns ops" anti-pattern, and what's the defence?**
    <details><summary>Show answer</summary>

    The cadence (weekly cost / biweekly capacity / weekly on-call / monthly postmortem) is on paper but no one actually runs the Monday cost review, nobody runs the Friday on-call review, the monthly postmortem review slips three months. The defence: an explicit **rota** with names attached to each cadence point. Platform lead owns Monday cost review; on-call primary owns Friday on-call review; platform lead owns monthly postmortem review. The rule: names attached to each cadence point; no name = no review = no discipline. A cadence with no owner is no cadence.

    </details>

2. **A team has been at 75% toil for two quarters. The platform lead says "we'll automate that later." What's the chapter's view of that response?**
    <details><summary>Show answer</summary>

    "We'll automate that later" is one of the three production traps named in the chapter. 75% toil for two quarters means the toil itself is a platform feature gap: something is missing that's forcing humans to intervene repeatedly. The fix isn't more individual effort; it's scheduling a **toil-reduction sprint**: identify the top three toilsome recurring tasks (manual cert rotation, manual scale events, manual dashboard updates), invest engineering time to automate them out. The 40/60 toil-to-feature ratio (mature) or 60/40 (greenfield) is the target; >60% for two quarters triggers a toil-reduction sprint as a quarter-level deliverable. "Later" without a date is the failure mode.

    </details>

3. **The capacity review surfaces a NodePool consistently at 75% utilization. The team's first instinct is to enable Cluster Autoscaler alongside Karpenter as a "safety net." What does the chapter recommend?**
    <details><summary>Show answer</summary>

    Don't. Running both Karpenter and Cluster Autoscaler doubles operational complexity for no gain. Karpenter already provisions nodes directly via the EC2 API, which is what Cluster Autoscaler does but more efficiently. The right answer for 75% utilization is **bump the pool's `limits.cpu` / `limits.memory`** in the Karpenter NodePool spec: that's safe because Karpenter still consolidates when load drops. The only case where you'd run both is a transition period (weeks, not months) migrating from CA to Karpenter where legacy ASG-based pools need CA while Karpenter takes over the rest. The chapter's discipline: "almost never" enable Cluster Autoscaler with Karpenter; pick one autoscaler per cluster.

    </details>

4. **Hands-on extension: run the Monday cost-review for the bookstore platform; open OpenCost + AWS Budgets, compare last week's spend, post the three numbers (total spend, $/tenant top-5, biggest WoW delta) in the team channel.**
    <details><summary>What you should see</summary>

    The total-spend number should match within ~24h-lag of Cost Explorer's reported figure. The $/tenant top-5 surfaces who's actually consuming compute: if the top tenant is "platform" (cluster-internals like Argo CD, Prometheus, Falco) that's expected; if it's a customer tenant with 5x the typical share, that's the conversation. The biggest WoW delta catches the surprises: a new test cluster someone spun up, a Karpenter pool that drifted up, an EBS snapshot lifecycle that's accumulating. The exercise's value isn't the numbers themselves; it's that **someone looks every Monday**: surprises caught in week 1 are usually cheaper to fix than the same surprises caught in week 4, because they have had less time to spread.

    </details>

5. **A privileged namespace has a security exception with a 12-month
   expiry. Nobody renewed it or removed it. What catches it, and what must an
   entry carry?**
    <details><summary>Show answer</summary>

    The monthly review. It renews or removes every exception that expires
    before the next review. An entry must carry a reason and an expiry date no
    more than 12 months out. This guide's CI runs `make gates-registry`, which
    fails an entry whose expiry has passed, so the registry cannot rot
    silently. Renew with a new reason, or remove the exception and bring the
    namespace back to `restricted`.

    </details>

6. **An alert is firing, the mode is `enforce`, and the receiver records
   `refused-rate-limit`. What does that tell you, and what do you do?**
    <details><summary>Show answer</summary>

    The rate limit refused a second real run inside its window. The alert
    fired again after a real run, so that run did not fix the cause, or the
    cause came back (6h). Do not raise the limit to make the page stop.
    Read the Job's log and find the cause in the worker, then fix that.
    The refusal is the
    signal for the sprint: a repeat page after a successful run is toil
    that the record now shows.

    </details>

7. **Why can the receiver not approve its own destructive run, and where
   does the approval's author appear?**
    <details><summary>Show answer</summary>

    The receiver's ServiceAccount has no `create` on ConfigMaps in the
    approvals namespace, so the API server refuses its call (6i). Only the
    approver identity can create an approval there, and one approval is
    good for one run (6i). The approval object
    holds the runbook and a reason, not the author. The author is in the
    API server audit log, if one is enabled, which records the user behind
    each request. The lab did not enable one. See
    [15.09](09-hotfix-workflow-and-breakglass.md) for building one.

    </details>

## Further reading

- **Google SRE Book ch.5: Eliminating Toil**
  <https://sre.google/sre-book/eliminating-toil/>; the foundational
  framework for toil-vs-engineering-time this chapter applies.
- **Google SRE Book ch.32: Evolving SRE engagement model**
  <https://sre.google/sre-book/evolving-sre-engagement-model/>; the
  organizational shape that supports a maturing platform team.
- **Google Site Reliability Workbook ch.8: On-Call**
  <https://sre.google/workbook/on-call/>; the workbook's update on
  on-call patterns; relevant to the weekly on-call review cadence.
- **OpenCost docs**
  <https://www.opencost.io/docs/>; the per-tenant cost-attribution
  tool the Monday cost review depends on.
- **Karpenter consolidation docs**
  <https://karpenter.sh/docs/concepts/disruption/>; the bin-packing
  + consolidation behaviour the biweekly capacity review observes.
- **AWS Cost Explorer + AWS Budgets docs**
  <https://docs.aws.amazon.com/cost-management/>; the AWS-side cost
  tools the cost review uses alongside OpenCost.
- **FinOps Foundation framework**
  <https://www.finops.org/framework/>; the cross-organizational
  discipline this chapter's cost-review cadence belongs to.
- **Karpenter metrics reference**
  <https://karpenter.sh/docs/reference/metrics/>; the `karpenter_nodepools_*`
  gauges the capacity review reads.
- **Prometheus Alertmanager configuration** (`webhook_config`,
  `http_config.authorization`):
  <https://prometheus.io/docs/alerting/latest/configuration/>; the
  receiver's bearer token and the route timing are set here.
- **Prometheus alerting rules** (`for`, the `ALERTS` series):
  <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/>;
  the series that the 6l query reads.
- **Kubernetes RBAC, referring to resources** (`resourceNames` cannot
  restrict `create`):
  <https://kubernetes.io/docs/reference/access-authn-authz/rbac/#referring-to-resources>
- **Immutable ConfigMaps**:
  <https://kubernetes.io/docs/concepts/configuration/configmap/#configmap-immutable>
- **Jobs** (`ttlSecondsAfterFinished`, `activeDeadlineSeconds`):
  <https://kubernetes.io/docs/concepts/workloads/controllers/job/>
- **Argo Events EventBus**:
  <https://argoproj.github.io/argo-events/eventbus/eventbus/>; why the
  lab uses a small receiver, and what a Sensor needs before the first
  alert. 13.08 has the drift Sensor with its `rateLimit`.
