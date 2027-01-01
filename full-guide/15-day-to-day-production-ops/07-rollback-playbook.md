# 15.07: Rollback playbook

> The production deepening of [Part 07 ch.05](../07-delivery/05-progressive-delivery.md)
> (Argo Rollouts auto-rollback) and [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md)
> (backup + DR): the three rollback **layers** every production
> platform needs: **code** (Argo CD / Argo Rollouts / Helm), **data**
> (Postgres PITR / S3 versioning / Velero), **config** (Argo CD
> Application git-revert), with the **decision tree** that picks the
> right layer per symptom, the **forward-compatible-schema** footgun
> that turns code rollback into data corruption, the **canary-blast-
> radius** trade-off during peak traffic, and the **monthly rollback
> drill** discipline that keeps the runbooks current.

**Estimated time:** ~30 min read · ~90 min hands-on, about 20 minutes more
for steps 5a to 5l

**Prerequisites:** [Part 15 ch.06](./06-progressive-delivery-in-production.md): automated canary rollback is the first layer · [Part 08 ch.02](../08-day-2-operations/02-backup-and-dr.md): backup + DR underpinning data rollback · [Part 14 ch.14](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md): Velero that anchors cluster-shaped rollback · [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): a local kind cluster for steps 5a to 5l

**Lab tier:** A (kind). Steps 0 to 5 are illustrative. Steps 5a to 5l are
run: run them only against a kind cluster you own. They are the output of
[`labs/15-07-migrations.sh`](../examples/security-lab/labs/15-07-migrations.sh),
shown in pieces, and the recording is
[`evidence/15-07.txt`](../examples/security-lab/evidence/15-07.txt).

**Extra recording:** the script ran on a kind cluster with one node
(Kubernetes v1.37.0, kind v0.33.0, kubectl v1.37.2) on a GitHub Actions
runner (4 vCPU, about 16 GiB): [run
50898942271](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50898942271).
It took about 3.5 minutes there, cluster set-up not counted, and passed 31
checks. Runs 1 to 3 used earlier versions of the script. Run 3 failed one
check, that the writer's longest pause during the backfill was under a
second, and the script was changed to check the server's lock waits instead.
Run 4 passed 29 checks. Run 5, the recording, added the advisory-lock step
of 5j. At the end the Pods used under 1.1 GiB of memory and the database was
1021 MB. The peak disk use was not measured.

To run it yourself you need `kubectl`, `docker` and `openssl`, and a kind
cluster built as in Part 00 ch.07, with the `restricted` Pod Security default.
The script makes no cluster of its own. From the repository root, with
the current context set to that cluster:

```sh
bash full-guide/examples/security-lab/labs/15-07-migrations.sh
```

It stops at the start if the context does not begin with `kind-`, if the
Docker engine is remote, or if a `p15-07-*` namespace already exists, because
its cleanup deletes the namespace it creates. The Postgres and writer
Deployments, the grants and the `writer_report()` function that the commands
below call live only in the script. Typing 5a to 5l by hand does not work
without them, so run the script.

**You'll know after this:**

- name the three rollback layers (code, data, config) and the tools that own
  each (Argo CD/Rollouts/Helm, Postgres PITR/S3 versioning/Velero, Argo CD
  git-revert)
- apply the decision tree that picks the right layer per symptom
- avoid the forward-compatible-schema footgun that turns code rollback into data
  corruption
- weigh the canary-blast-radius trade-off during peak traffic when deciding
  "rollback now or pause"
- run the monthly rollback drill that keeps every runbook fresh
- run a schema change on a live table without a long stop to its writers

<!-- tags: rollback, dr, day-2, argo-rollouts, velero, postgres, migrations -->

## Why this exists

[Part 07 ch.05](../07-delivery/05-progressive-delivery.md) shipped the
**automated** rollback: an Argo Rollouts AnalysisRun fails three times,
the controller scales the canary ReplicaSet to zero, the stable comes
back. That's the **best case**: a regression caught inside the canary
window, by metrics, before any human is paged. It works for code
regressions that produce visible 5xx or latency signals on the canary
slice.

It does **not** cover the cases that produce most of the rollback
work in production:

1. **Regressions that ride past the canary.** A 0.05% error rate
   (a success rate of 0.9995) passes the 0.999 gate in 15.06; the canary promotes;
   the regression accumulates at 100% over hours. Now you're rolling
   back a fully-promoted release.
2. **Regressions that aren't in the code.** A bad Helm values change.
   A new NetworkPolicy that blocks egress to a backing service. A
   Kustomize patch that drops a critical resource limit. The code
   is fine; the **config** changed.
3. **Regressions that aren't in the cluster.** A bad SQL migration
   that ran ahead of the binary. An app bug that double-charged.
   A user-error `DELETE * FROM orders`. The K8s objects are healthy;
   the **data** is wrong.
4. **Regressions that aren't even Kubernetes.** A bad S3 object
   uploaded by a customer. An accidental S3 prefix delete by an
   internal cleanup script.

Each case has a different rollback tool, a different blast radius, a
different recovery time. The **single biggest cause** of extended
outages is **picking the wrong tool**: reverting in Git when
the bad change was a Kustomize patch (no-op; ops keep failing);
reverting a commit when the bad change was a SQL migration
(now the binary is rolled back AND the data is corrupted because the
old binary can't read the new schema).

This chapter is the **rollback playbook**: the three-layer mental model,
the decision tree, and the runbooks (in `examples/bookstore-platform/
rollback/`) the on-call follows at 3am. [Part 13 ch.12](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)'s
runbook discipline applies; this chapter adds the rollback-specific
runbooks to the tree.

> **In production:** Without this chapter, the team has Argo Rollouts'
> auto-rollback for the regressions a canary catches, and ad-hoc,
> Slack-driven recovery for the rest. Ad-hoc recovery means: longer
> outages, data loss from picking the wrong tool, postmortems that name
> the tooling gap that already had an obvious fix.

## Mental model

**Rollback in production = (the right LAYER for the symptom) × (a
runbook structured so the on-call can execute it without thinking) ×
(a monthly drill that proves the runbook still works).** The three
layers are not interchangeable; picking the wrong layer is the most
common rollback failure mode.

- **The three layers: code, data, config.**
  - **Code.** The binary serving traffic regressed; the data is fine;
    the config is fine. **Tool**: a revert PR that Argo CD syncs, or Argo Rollouts
    `abort` for an in-flight canary. **RTO**: 30 seconds to 5
    minutes for an abort; a revert adds review. **Risk**: a forward-only DB migration makes this layer
    insufficient (see the footgun).
  - **Data.** The binary is fine; the config is fine; some mutation
    in Postgres / S3 / a whole namespace is wrong. **Tool**: a new CNPG
    Cluster bootstrapped from a backup and its WAL, S3 object-version
    restore, Velero restore. **RTO**: 5 minutes to 4 hours depending on
    data size + PV count. **Risk**: customer-visible downtime + lost
    writes between bad mutation and recovery cut-over.
  - **Config.** The binary is fine; the data is fine; a Helm values
    edit, a Kustomize patch, a NetworkPolicy, a Crossplane
    Composition revision is wrong. **Tool**: git-revert the bad PR +
    Argo CD sync. **RTO**: 2 to 10 minutes (the PR review is the
    bottleneck). **Risk**: Argo CD auto-sync fighting the manual
    revert if the PR doesn't merge cleanly. The RTO figures are example
    targets, not measurements: the monthly drill replaces them with
    measured numbers.
- **The decision tree.** The on-call's first 60 seconds is **not**
  "let me dig into the symptom"; it's **"which LAYER is this?"**.
  The decision is symptom-driven (see Diagram A). The full tree
  lives in `examples/bookstore-platform/rollback/README.md`; this
  chapter teaches the shape, not the mechanics.
- **The forward-compatible-schema footgun.** A code release with a
  forward-only DB migration breaks the "code rollback alone" path.
  The mitigation discipline:
  - **Expand-contract migrations.** Phase 1 of the schema change
    ADDS columns / tables; Phase 1 of the code USES the new columns
    if present, falls back to old. Phase 2 of the code switches to
    only-new path; Phase 3 of the schema DROPS old columns. Three
    deploys; each one is independently rollback-safe. The
    discipline costs three deploys but earns "code rollback always
    works".
  - **Pre-flight check.** Every code rollback runbook starts with a
    `git diff` of the migration directory between the bad SHA and
    the rollback target. If empty / additive only: safe. If
    DROP / ALTER / NOT NULL on existing column: stop; data-layer
    rollback is required first (`data-rollback-postgres-pitr.md`).
- **The peak-traffic trade-off.** A canary that's already at 50%
  caught a regression. The choice:
  - **Abort the canary** (the conservative move). Scale canary RS to
    0, stable RS to 100%. The 50% of users currently on the canary
    are briefly served by stable Pods that need to scale up: a
    capacity event during peak. Possible **brown-out** as the stable
    RS scales.
  - **Hold and observe** (the dangerous move). The canary is at 50%;
    the regression is mild; the team bets it won't get worse before
    the next deploy. Sometimes correct; usually a postmortem with
    the action item "we should have rolled back immediately".
  - **The discipline**: keep the stable ReplicaSet at full size for the whole
    canary, so an abort moves no traffic onto a stable that is still
    scaling. That needs `trafficRouting`, as in the catalog Rollout of
    [Part 15 ch.06](06-progressive-delivery-in-production.md): the weight
    moves at the router, and `dynamicStableScale` stays off (its default),
    so stable keeps its replicas ([Argo Rollouts canary docs](https://argoproj.github.io/argo-rollouts/features/canary/)).
    The replica-based Rollout in
    `examples/bookstore/argocd/rollouts/catalog-rollout.yaml` has no router.
    Its canary is a share of `replicas`, so an abort at 50% leaves stable at
    half capacity until it is scaled back. Use that file to learn the
    mechanics, not as the abort-capacity pattern. The canary is additive only
    with `trafficRouting`.
- **Monthly rollback drills.** Without exercise, every rollback
  runbook is stale within 90 days. The Bookstore Platform's monthly
  DR drill ([Part 13 ch.12](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md))
  rotates through:
  - Month 1: code rollback (Argo CD).
  - Month 2: code rollback (Argo Rollouts).
  - Month 3: data rollback (Postgres PITR).
  - Month 4: data rollback (Velero namespace).
  - Repeat.
  - Each drill outputs the three numbers: RTO actual, RPO actual
    (where applicable), human action time. The runbooks not
    exercised in 90 days carry a STALE banner.

The trap to keep in view: **a rollback is not a victory; it's a debt
to repay**. Every rollback is followed by (a) a postmortem and (b) a
forward fix that re-introduces the change without the regression.
Skipping the forward fix means the team has the same release blocked
for weeks; the team's velocity drops; pressure to skip the next
canary builds. The discipline: a rollback opens a ticket; the
ticket is owned; the forward fix is shipped within the same sprint
the rollback happened. Otherwise the rollback was a tax on the team's
future, not a fix.

> **In production:** Rollback ≠ undo. A rollback restores function;
> it does NOT restore time. Customer trust, lost orders, the
> on-call's sleep: none of it is rolled back. The discipline of
> rollback-drills + forward-fixes is what makes the rollback
> tool affordable. A team that needs rollback every week has a CI
> investment problem, not a rollback problem.

## Threats and controls

A rollback redeploys an older release, so its threats are what that release
carries back into the cluster.

| Threat | Control | Deeper |
|---|---|---|
| The target digest now fails verification, or carries a fixable CRITICAL or HIGH CVE that the current digest does not have | Roll back to a digest, never a tag. Verify its signature and scan it before the rollback starts (the checks in step 2). On a failure, stop and roll forward to a patched, signed digest, or flip a flag | [15.04](04-multi-environment-promotion.md) for digest promotion, [15.03](03-image-signing-and-provenance.md) for signing, [05.03](../05-security/03-supply-chain.md) for the concept |
| A data restore brings back a Secret or a database role that was rotated after the backup, so an old credential works again | Secrets come from the store through ESO, which overwrites a restored Secret with the current value. The restore also brings back role passwords inside Postgres, so the application roles are re-rotated after the cutover (section 3). A backup that held an exposed credential starts a rotation, not a restore | [15.05](05-production-secrets-vault-eso.md) for stores and rotation, [05.04](../05-security/04-secrets-and-cluster-hardening.md) for the concept |
| A schema change holds a table lock while the application writes to it, or runs from every replica with the table owner's credentials | Give each DDL statement a `lock_timeout` and each build a `statement_timeout`. Run the migration once, as a Job before the rollout, with the owner credential held only by that Job. The application role cannot run DDL | Steps 5c to 5j, and "How it works under the hood" |

## Diagrams

### Diagram A: the rollback decision tree (Mermaid)

```mermaid
flowchart TD
    sym["Symptom: customer-visible regression"]
    when{"Did a deploy land<br/>in the last 30 minutes?"}
    what{"What changed in the deploy?"}
    flag{"Could a feature-flag flip<br/>mitigate first?"}
    flagged["FLAG FLIP<br/>(delivery delay)<br/>see ch.08"]
    code["Image-tag bump only?"]
    config["Helm values / Kustomize<br/>patch / NetworkPolicy<br/>edit?"]
    schema{"Did the deploy include a<br/>NON-additive SQL migration?<br/>(DROP / ALTER NOT NULL)"}
    rb_code["CODE rollback<br/>code-rollback-argocd / rollouts / helm.md"]
    rb_config["CONFIG rollback<br/>config-rollback-argocd-app.md"]
    rb_data["DATA rollback FIRST<br/>data-rollback-postgres-pitr.md<br/>(then code rollback)"]
    sec{"Target digest verifies and<br/>adds no fixable CRITICAL or HIGH CVE?"}
    other{"Symptom WITHOUT a deploy?"}
    cust_data{"Customer-uploaded S3<br/>object missing?"}
    ns_gone{"Whole namespace<br/>missing?"}
    rb_s3["DATA rollback<br/>data-rollback-s3-versioning.md"]
    rb_velero["DATA rollback<br/>data-rollback-velero.md"]
    investigate["NOT a rollback case;<br/>open the alert runbook"]

    sym --> when
    when -->|"yes"| flag
    when -->|"no"| other

    flag -->|"yes — try first"| flagged
    flag -->|"no — must rollback"| what

    what -->|"image bump"| code
    what -->|"values / patch"| config

    code --> schema
    schema -->|"NO"| sec
    schema -->|"YES"| rb_data
    sec -->|"yes"| rb_code
    sec -->|"no: flip the flag or roll forward"| flagged

    config --> rb_config

    other -->|"data missing in S3"| cust_data
    other -->|"namespace gone"| ns_gone
    other -->|"none of the above"| investigate
    cust_data --> rb_s3
    ns_gone --> rb_velero
```

### Diagram B: the three layers and their tools (ASCII)

```text
ROLLBACK LAYER        SYMPTOM                                    TOOL                        RTO
─────────────────     ────────────────────────────────────────   ─────────────────────       ───────────
CODE                  bad binary; data fine; config fine         git revert PR, Argo CD sync   PR review + sync
                                                                 kubectl argo rollouts abort   30s-2m (in-flight canary)
─────────────────     ────────────────────────────────────────   ─────────────────────       ───────────
DATA                  bad data in Postgres                       new CNPG Cluster (recovery) 15-90m
                      bad data in S3                             aws s3api delete-object     2-10m
                                                                   (the delete-marker version)
                      whole namespace gone                       velero restore create       5-30m
─────────────────     ────────────────────────────────────────   ─────────────────────       ───────────
CONFIG                bad Helm values / Kustomize patch          git revert + argocd sync    2-10m
                      bad NetworkPolicy / ResourceQuota          git revert + argocd sync    2-10m
                      bad Crossplane Composition                 git revert + revision-ref   5-20m
─────────────────     ────────────────────────────────────────   ─────────────────────       ───────────

PRE-FLIGHT (every rollback):
  1. Could a feature-flag flip mitigate first? (lower blast radius;
     faster only if the flag delivery is)
  2. Did the bad release include a forward-only DB migration? (if yes:
     DATA rollback FIRST; CODE rollback alone corrupts data)
  3. What's the blast radius? One tenant / one region / cluster-wide?
  4. Does the target digest verify, and does it carry no fixable CRITICAL
     or HIGH CVE that the current digest lacks? If not, flip the flag or
     roll forward.
```

### Diagram C: the expand-contract migration that makes rollback safe (Mermaid)

```mermaid
flowchart LR
    deploy1["Deploy 1 (expand)<br/>SQL: ADD COLUMN new_field NULL<br/>App: USE new_field IF PRESENT,<br/>FALLBACK to old_field"]
    deploy2["Deploy 2 (use new)<br/>App: USE new_field ONLY<br/>SQL: no change"]
    deploy3["Deploy 3 (contract)<br/>SQL: DROP COLUMN old_field<br/>App: no change"]

    deploy1 --> deploy2 --> deploy3

    rb1[("Rollback of Deploy 1:<br/>safe — old_field still there;<br/>new_field is just unused")]
    rb2[("Rollback of Deploy 2:<br/>safe — Deploy 1's<br/>fallback path activates")]
    rb3[("Rollback of Deploy 3:<br/>NEEDS DATA RECOVERY<br/>(old_field is gone)")]

    deploy1 -.- rb1
    deploy2 -.- rb2
    deploy3 -.- rb3
    %% order: rb1 rb2 rb3
    %% beside: deploy1 rb1
    %% beside: deploy2 rb2
    %% beside: deploy3 rb3
    %% icon: rb1 note
    %% icon: rb2 note
    %% icon: rb3 note
```

## Hands-on with the Bookstore Platform

We walk the three layers against the Bookstore Platform's catalog
service. The order: (1) prerequisites; (2) walk the decision tree
through a simulated regression; (3) execute a code rollback (Argo
Rollouts); (4) execute a data rollback (CNPG PITR, dry-run);
(5) execute a config rollback (Argo CD git-revert).

The output after `#` in these blocks is illustrative: it describes a
made-up incident, not a captured run. Steps that call AWS are reference
only and were not run for this chapter. Steps 5a to 5l are different: they
were run, and their output is the transcript's.

### 0. Prerequisites: runbooks, Argo CD, Argo Rollouts, Velero

```sh
# The runbook tree, one file per runbook:
ls examples/bookstore-platform/rollback/
# README.md
# code-rollback-argocd.md
# code-rollback-rollouts.md
# code-rollback-helm.md
# config-rollback-argocd-app.md
# data-rollback-postgres-pitr.md
# data-rollback-s3-versioning.md
# data-rollback-velero.md

# Argo CD CLI configured against the platform's Argo CD.
argocd context bookstore-platform-us-east

# Argo Rollouts kubectl plugin.
kubectl argo rollouts version

# Velero CLI configured against the platform's Velero install
# (Part 14 ch.14):
velero version

# CNPG operator running (the platform-base path):
kubectl -n cnpg-system get pods
```

### 1. Walk the decision tree (a simulated regression)

```sh
# A page fires at HH:MM UTC:
# [PAGE] BookstoreCatalogP99Latency
# Region: us-east; Tenant: acme-books; p99 = 1.2s

# Step 1 (60s): when did the last deploy land?
argocd app history bookstore-catalog-us-east | head -4
# ID  DATE                      REVISION  SOURCE
# 42  2026-05-20 14:22:13 UTC   d8f3c2a   image-tag bump only
# 41  2026-05-20 11:08:51 UTC   a1b2c3d   no changes
# 40  2026-05-19 17:42:09 UTC   9e8d7c6   values.yaml: CPU request

# 42 landed 5 min before the alert. STRONG signal.

# Step 2 (60s): could a flag flip mitigate? Check the flag service
# (ch.08) for the flag the release touched.
# The bad release enabled meilisearch_v1 for acme-books. A flag flip
# to legacy_postgres_ilike would mitigate.

# Decision: FLIP THE FLAG FIRST. ch.08 runbook.
# (After flag flip, write the rollback PR for the bad image bump.)
```

### 2. Execute a code rollback: the Argo Rollouts path

Before a rollback that deploys an older digest, check that digest. A git revert, or a commit that re-pins an older digest, deploys it
again. An abort keeps the stable ReplicaSet that already runs, so it
pulls nothing new. Name the image by digest, because a tag can move
([15.04](04-multi-environment-promotion.md)). In the block, `<TARGET-SHA>` is
the GitOps commit you roll back to, `<PATH-TO-ROLLOUT>` is the Rollout file
in that repository, `<TARGET-DIGEST>` is the digest the first command prints,
and `<WORKFLOW-SUBJECT>` and `<OIDC-ISSUER>` are the signing identity and
issuer of [15.03](03-image-signing-and-provenance.md).

```sh
# The target digest, from the Git revision you roll back to.
git -C ./bookstore-platform-config show <TARGET-SHA>:<PATH-TO-ROLLOUT> \
  | grep 'image:'
#   image: ghcr.io/acme/catalog@sha256:<TARGET-DIGEST>

# The signature, bound to the workflow that built it (15.03).
cosign verify \
  --certificate-identity <WORKFLOW-SUBJECT> \
  --certificate-oidc-issuer <OIDC-ISSUER> \
  ghcr.io/acme/catalog@sha256:<TARGET-DIGEST>

# Fixable CRITICAL or HIGH CVEs. Exit 1 means the target has one: compare
# it with the current digest before you decide.
trivy image --ignore-unfixed --severity CRITICAL,HIGH --exit-code 1 \
  ghcr.io/acme/catalog@sha256:<TARGET-DIGEST>
```

A failed signature means the digest is not what CI built. A CVE means the
rollback ships it again. Stop, and roll forward to a patched, signed digest
or flip the flag. Record the decision in the incident.

```sh
# Walk through code-rollback-rollouts.md. The catalog service is a
# Rollout (not a plain Deployment).
kubectl argo rollouts get rollout catalog \
  -n bookstore-platform-catalog
# Status:        Paused
# Strategy:      Canary; Step 4/9; SetWeight 25
# Images:        ghcr.io/acme/catalog:v1.5.0 (stable)
#                ghcr.io/acme/catalog@sha256:<CANARY-DIGEST> (canary)

# AnalysisRun status?
kubectl -n bookstore-platform-catalog get analysisruns

# If the AnalysisRun caught it, the rollout is already Degraded; the
# controller already scaled canary RS to 0. Otherwise:

kubectl argo rollouts abort catalog -n bookstore-platform-catalog
# rollout 'catalog' aborted
# The abort keeps the new image in spec.template. The git revert in
# step 4 is what keeps a later sync from bringing it back.

# Wait for stable.
kubectl argo rollouts get rollout catalog \
  -n bookstore-platform-catalog -w

# Verify metric recovery, with the query path the SLO gate in 15.06 uses.
kubectl -n monitoring exec -ti \
  prometheus-kube-prometheus-stack-prometheus-0 -c prometheus -- \
  promtool query instant http://localhost:9090 \
  'histogram_quantile(0.99, sum by (le) (rate(catalog_http_request_duration_seconds_bucket{namespace="bookstore-platform-catalog"}[5m])))'
# Expect: drops below 0.5 within 2-3 minutes.
```

### 3. The data-rollback dry-run: Postgres PITR via CNPG

The full procedure is destructive (creates a recovered cluster +
cuts over the application). We **dry-run** the discovery + planning
phases here; the destructive steps belong in the monthly DR drill.

```sh
# Step 1: identify the affected cluster.
kubectl -n cnpg-system get clusters

# Step 2: identify the target time. Suppose the regression at HH:MM
#   wrote bad rows for 5 minutes; the safe target is HH:MM - 1 minute.

# Step 3: confirm PITR is even possible for this target.
kubectl -n cnpg-system get cluster bookstore-platform-cnpg-orders \
  -o jsonpath='{.status.firstRecoverabilityPointByMethod}{"\n"}'
# {"plugin":"2026-05-15T12:00:00Z"}
# If target > that timestamp -> PITR is possible.

```

The recovery Cluster assumes the source backs up through the Barman Cloud
plugin. The examples in this guide still use the native `barmanObjectStore`
method, which CloudNativePG deprecated in 1.26 and removes in 1.32. Move the
backups to the plugin before you rely on this path.

**Step 4 is a dry run.** Save this Cluster as `recovery-cluster.yaml`:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: orders-recovered
  namespace: cnpg-system
spec:
  instances: 1                 # dry run: one instance; production runs three
  seccompProfile:
    type: RuntimeDefault
  podSecurityContext:          # merged with the operator's defaults
    runAsNonRoot: true
    runAsUser: 26              # the postgres user in the CloudNativePG image
    runAsGroup: 26
    fsGroup: 26
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: ["ALL"]
  storage:
    size: 100Gi
    storageClass: <encrypted-storage-class>
  resources:
    requests:
      cpu: 250m
      memory: 512Mi
    limits:
      memory: 1Gi
  bootstrap:
    recovery:
      source: orders-cold
      recoveryTarget:
        targetTime: "2026-05-20 13:43:00.000000+00"
  externalClusters:
    - name: orders-cold
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: orders-backup   # the ObjectStore with the backups
          serverName: bookstore-platform-cnpg-orders
```

```sh
kubectl apply --dry-run=server -f recovery-cluster.yaml
```

The dry run needs the CloudNativePG CRDs. Without them it fails with
`no matches for kind`. This chapter did not run it: the manifest was checked
against the Cluster schema in the CloudNativePG repository instead. The full
procedure (apply and cut over) is in data-rollback-postgres-pitr.md.

**After any data restore, rotate the roles.** A PITR or Velero restore also
restores the role passwords stored inside Postgres. A credential rotated
after the backup can log in again, even though ESO has written the current
value to the Secret. After the cutover, rotate every static application role
the restore brought back. For dynamic Vault roles, confirm that the roles
created before the backup have passed their `VALID UNTIL`. ESO's refresh
updates the Secret only; it does not change the password inside the database.

### 4. The config-rollback exercise: `git revert` + Argo CD sync

```sh
# Suppose PR a1b2c3d landed a bad ResourceQuota change:
# resourcequota-catalog.yaml: cpu: 10 -> 2
# Effect: catalog Pods OOM-evicted because they can't scale.

# Step 1: locate the bad PR.
git -C ./bookstore-platform-config log --oneline -n 5 main

# Step 2: revert.
git -C ./bookstore-platform-config checkout -b revert-resourcequota
git -C ./bookstore-platform-config revert a1b2c3d
git -C ./bookstore-platform-config push origin revert-resourcequota
gh pr create --title "Revert: catalog ResourceQuota cpu cap" \
  --body "Reverts a1b2c3d (caused evictions)."

# Step 3: get the revert reviewed and merged. A P0 gets the fast review
# path. Breakglass merges belong to 15.09, not to this step.

# Step 4: Argo CD picks up the new commit on its next refresh, or sooner
# through a webhook.
argocd app get bookstore-platform-tenant-acme-books
# Sync Status: Synced from <revert-SHA>

# Step 5: verify.
kubectl -n bookstore-platform-acme-books describe resourcequota
# Used  cpu: 5     Hard: 10  -> old quota back
```

### 5. The monthly drill

Add the rollback runbooks to the monthly DR cadence (Part 13 ch.12). Each
month, pick one runbook, exercise it in a non-prod tenant, time detection,
decision and mitigation, and record the three numbers in a dated drill note.
`dr-drill-script.sh` writes that note for the regional drill. The rollback
drills write theirs by hand, because the example tree has no exercise
scripts for them yet.

### 5a to 5l. Online schema migrations on a live table (run)

**Run it with its script.** The blocks in steps 5a to 5l show what
[labs/15-07-migrations.sh](../examples/security-lab/labs/15-07-migrations.sh)
runs, so do not paste them as they stand.

Steps 5a to 5l run the schema changes that the review standard below
warns about, against a table that is being written to while they run. The
output in them is the lab's own, from
`examples/security-lab/evidence/15-07.txt`. The lab ran on tier A: a kind
cluster with one node, Kubernetes 1.37.0. Postgres 16.16 runs as a
Deployment, pinned by digest (5k prints it), as uid 70, with
`log_lock_waits` and `log_checkpoints` on. Those two settings are where the
server-log lines in 5c and 5h come from. The table `orders` holds 4,000,000
rows. The lab builds its own namespace, `p15-07-db`, at `restricted`, with a
default-deny ingress NetworkPolicy and one allow rule: only Pods labelled
`db-client` reach Postgres on 5432. Step 5l deletes the namespace. The
Postgres and writer Deployments, the grants and `writer_report()` are long,
and they live only in the lab script. The commands in 5a to 5l call them
(`deploy/postgres`, `deploy/writer`, the `app` role).

#### 5a and 5b: the table, the writer and its rate

```sh
kubectl create namespace p15-07-db
kubectl label namespace p15-07-db pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl get ns -L pod-security.kubernetes.io/enforce | grep 'NAME\|p15-07'
```

<!-- gate: output -->
```text
namespace/p15-07-db created
namespace/p15-07-db labeled
NAME                 STATUS   AGE   ENFORCE
p15-07-db            Active   0s    restricted
```

The table has five columns and a primary key. The role `app` has `SELECT`
and `INSERT` on it and nothing else, and the writer connects as `app`.

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c \
  "SELECT count(*) AS rows, pg_size_pretty(pg_table_size('orders')) AS table_size, pg_size_pretty(pg_indexes_size('orders')) AS indexes FROM orders"
```

<!-- gate: output -->
```text
  rows   | table_size | indexes 
---------+------------+---------
 4000000 | 230 MB     | 86 MB
(1 row)
```

The writer is a Deployment that runs one `INSERT` every 50 ms (`\watch
0.05` in `psql`), about 20 rows a second. Each step writes one row to
`lab_results`. Its `writes` column counts the rows the writer inserted while
the change ran. Its `longest_gap_ms` column is the longest time between two
consecutive inserts, read from the rows' own `created_at`. A step that
writes almost nothing, or whose gap passes a second, has stopped the writer.
The baseline is ten seconds with nothing running. Every later step wraps its
change in the same lines: the row id and the time before the change, the time
after it, and the report.

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
SELECT pg_sleep(10) \g /dev/null
SELECT clock_timestamp() AS t1 \gset
INSERT INTO lab_results SELECT '5b baseline', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
```

<!-- gate: output -->
```text
    step     | seconds | writes | longest_gap_ms 
-------------+---------+--------+----------------
 5b baseline |   10.00 |    200 |             50
(1 row)
```

The baseline is 200 writes in 10 seconds, with a longest gap of 50 ms. The
steps below show only the change. Each one runs between the same timing lines.

#### 5c: a plain CREATE INDEX blocks the writer

A plain `CREATE INDEX` takes a `SHARE` lock on the table. An `INSERT` takes
`ROW EXCLUSIVE`, and the two conflict, so the insert waits until the build
finishes ([`CREATE INDEX`][pg-createindex], [explicit locking][pg-locking]).
The lab starts the build in the background, waits until `pg_locks` shows
its lock, and reads the lock table while the build runs. The wait loop is
left out here. `$work` is the lab's scratch directory.

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X > "$work/plain.out" 2>&1 <<'SQL' &
SELECT max(id) AS i0, clock_timestamp() AS t0 FROM orders \gset
CREATE INDEX orders_customer_idx ON orders (customer_id);
SELECT clock_timestamp() AS t1 \gset
SELECT pg_sleep(2) \g /dev/null
INSERT INTO lab_results SELECT '5c plain index', * FROM writer_report(:i0, :'t0', :'t1') RETURNING *;
SQL
# ... wait until pg_locks shows a ShareLock on orders ...
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT l.mode, l.granted, a.usename, left(a.query, 44) AS query FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE a.backend_type = 'client backend' AND l.relation = 'orders'::regclass AND l.mode IN ('ShareLock', 'RowExclusiveLock') ORDER BY l.granted DESC"
wait
cat "$work/plain.out"
kubectl logs -n p15-07-db deploy/postgres | grep -m1 'still waiting for RowExclusiveLock'
```

<!-- gate: output -->
```text
       mode       | granted | usename  |                    query                     
------------------+---------+----------+----------------------------------------------
 ShareLock        | t       | postgres | CREATE INDEX orders_customer_idx ON orders (
 RowExclusiveLock | f       | app      | INSERT INTO orders (customer_id, total_cents
(2 rows)
# ...
CREATE INDEX
      step      | seconds | writes | longest_gap_ms 
----------------+---------+--------+----------------
 5c plain index |    1.80 |      0 |           1839
# ...
2026-12-21 21:22:17.938 UTC [192] LOG:  process 192 still waiting for RowExclusiveLock on relation 16386 of database 16384 after 1000.066 ms at character 13
```

The build holds `ShareLock`, and the writer's `RowExclusiveLock` is not
granted. The build took 1.80 s. The writer made no writes in that window and
its longest gap was 1839 ms. The server log names the wait too.

#### 5d and 5e: CONCURRENTLY, and what it cannot do

`CREATE INDEX CONCURRENTLY` builds without a lock that stops inserts,
updates or deletes. It scans the table twice. Before each scan it waits for
transactions that have modified the table, and after the second scan it
waits for any transaction whose snapshot is older than that scan, so a long
transaction can hold the build open without blocking writers
([`CREATE INDEX`][pg-createindex]). Here the build
took 2.73 s, and the writer kept going: 53 writes, with a longest gap of 128
ms.

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
DROP INDEX CONCURRENTLY orders_customer_idx;
-- timing lines as in 5b, step name '5d concurrent index'
CREATE INDEX CONCURRENTLY orders_customer_idx ON orders (customer_id);
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
```

<!-- gate: output -->
```text
DROP INDEX
CREATE INDEX
        step         | seconds | writes | longest_gap_ms 
---------------------+---------+--------+----------------
 5d concurrent index |    2.73 |     53 |            128
(1 row)
# ...
        index        | indisvalid 
---------------------+------------
 orders_pkey         | t
 orders_customer_idx | t
(2 rows)
```

The statement cannot run in a transaction block. A migration tool that wraps
every file in a transaction therefore cannot run it. The lab shows the
refusal on purpose:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
BEGIN;
CREATE INDEX CONCURRENTLY orders_status_idx ON orders (status);
ROLLBACK;
SQL
```

<!-- gate: output -->
```text
BEGIN
ROLLBACK
ERROR:  CREATE INDEX CONCURRENTLY cannot run inside a transaction block
```

A concurrent build that fails leaves an `INVALID` index. In step 5e the
lab sets `statement_timeout` to 500 ms, which is too short for the build,
on purpose:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SET statement_timeout = '500ms';
CREATE INDEX CONCURRENTLY orders_created_idx ON orders (created_at);
RESET statement_timeout;
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
```

<!-- gate: output -->
```text
SET
ERROR:  canceling statement due to statement timeout
RESET
        index        | indisvalid 
---------------------+------------
 orders_pkey         | t
 orders_customer_idx | t
 orders_created_idx  | f
(3 rows)
```

The index is still listed, with `indisvalid` false. Queries ignore it, and
writes still pay for keeping it up to date. The lab drops it and builds it
again:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
DROP INDEX CONCURRENTLY orders_created_idx;
CREATE INDEX CONCURRENTLY orders_created_idx ON orders (created_at);
SELECT indexrelid::regclass AS index, indisvalid FROM pg_index WHERE indrelid = 'orders'::regclass ORDER BY 1;
SQL
```

<!-- gate: output -->
```text
DROP INDEX
CREATE INDEX
        index        | indisvalid 
---------------------+------------
 orders_pkey         | t
 orders_customer_idx | t
 orders_created_idx  | t
(3 rows)
```

A migration tool needs a no-transaction mode for a file like this one.
Atlas has one: `migrate apply --tx-mode none`, and the `atlas:txmode none`
header in the file ([Atlas apply][atlas-apply], [Atlas lint][atlas-lint]).
The lab did not run Atlas. The other recovery from an `INVALID` index is
`REINDEX INDEX CONCURRENTLY`, which the lab did not run either.

#### 5f: an ALTER TABLE queues behind a reader, and writers behind it

`ADD COLUMN` with no default changes only the catalog. But `ALTER TABLE`
takes `ACCESS EXCLUSIVE` unless the docs say otherwise
([`ALTER TABLE`][pg-altertable]), and `ACCESS EXCLUSIVE` conflicts with every
other lock mode ([explicit locking][pg-locking]). The lab starts a reader
that holds an `ACCESS SHARE` lock on `orders` for eight seconds: `SELECT
pg_sleep(8) FROM orders LIMIT 1`. The transcript prints only a comment where
the script starts it. Then it runs the change with no `lock_timeout`:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
-- timing lines as in 5b, step name '5f no lock_timeout'
ALTER TABLE orders ADD COLUMN note text;
SQL
```

<!-- gate: output -->
```text
ALTER TABLE
        step        | seconds | writes | longest_gap_ms 
--------------------+---------+--------+----------------
 5f no lock_timeout |    7.90 |      0 |           7922
(1 row)
```

The `ALTER TABLE` waited for the reader, and the writer waited behind the
`ALTER TABLE`: a pause of 7.9 s for a change that does no work. This queue is
**measured here, not documented**: the explicit-locking page lists which
modes conflict, and it does not say that a waiting request holds back the
ones that arrive after it. The same change with `lock_timeout` set to one
second gives up while the reader is still running. The failure is deliberate:
the timeout cancels the `ALTER TABLE` on purpose.

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
-- timing lines as in 5b, step name '5f lock_timeout 1s'
SET lock_timeout = '1s';
ALTER TABLE orders ADD COLUMN note2 text;
RESET lock_timeout;
SQL
```

<!-- gate: output -->
```text
SET
ERROR:  canceling statement due to lock timeout
RESET
        step        | seconds | writes | longest_gap_ms 
--------------------+---------+--------+----------------
 5f lock_timeout 1s |    1.00 |      1 |           1033
(1 row)
```

The writer paused for about one second, and the error names the lock
timeout. The migration did not happen, so the plan is to retry. When the
reader has finished, the retry goes through, and the lab drops its two scratch
columns:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SET lock_timeout = '1s';
ALTER TABLE orders ADD COLUMN note2 text;
ALTER TABLE orders DROP COLUMN note, DROP COLUMN note2;
SQL
```

<!-- gate: output -->
```text
SET
ALTER TABLE
ALTER TABLE
```

#### 5g: a constant default is metadata, a volatile default is not

With a constant default the table keeps its file: the docs say the value is
kept in the catalog, so no rewrite happens ([`ALTER TABLE`][pg-altertable]).
`pg_relation_filenode` shows it. The file number is 16386 before and after,
and the writer's longest gap is the 50 ms of the baseline:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT pg_relation_filenode('orders') AS f0 \gset
-- timing lines as in 5b, step name '5g constant default'
ALTER TABLE orders ADD COLUMN channel text DEFAULT 'web';
SELECT :f0 AS filenode_before, pg_relation_filenode('orders') AS filenode_after;
SQL
```

<!-- gate: output -->
```text
ALTER TABLE
 filenode_before | filenode_after 
-----------------+----------------
           16386 |          16386
(1 row)
# ...
        step         | seconds | writes | longest_gap_ms 
---------------------+---------+--------+----------------
 5g constant default |    0.00 |      0 |             50
(1 row)
```

A volatile default rewrites the whole table and its indexes. The lab uses
`clock_timestamp()`. The file changed from 16386 to 16411, and the writer
paused for 16.2 s:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
SELECT pg_relation_filenode('orders') AS f0 \gset
-- timing lines as in 5b, step name '5g volatile default'
ALTER TABLE orders ADD COLUMN touched_at timestamptz DEFAULT clock_timestamp();
SELECT :f0 AS filenode_before, pg_relation_filenode('orders') AS filenode_after;
ALTER TABLE orders DROP COLUMN touched_at;
SQL
```

<!-- gate: output -->
```text
ALTER TABLE
 filenode_before | filenode_after 
-----------------+----------------
           16386 |          16411
(1 row)
# ...
        step         | seconds | writes | longest_gap_ms 
---------------------+---------+--------+----------------
 5g volatile default |   16.19 |      2 |          16173
(1 row)
```

The lab then drops the column. `DROP COLUMN` is quick, but the docs say it
does not reclaim the space, because the column is not removed from the rows
([`ALTER TABLE`][pg-altertable]). The lab did not measure that. The table is
323 MB when 5h starts, up from 230 MB, and the lab took no size reading
between, so it does not say how much of that growth is this rewrite.

#### 5h: expand, dual write, then a backfill in batches

The expand step adds a nullable column, which is a catalog change. Then the
writer's ConfigMap changes so that new rows fill both columns, and the
writer's rollout finishes before the backfill starts:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "ALTER TABLE orders ADD COLUMN total_eur_cents int"
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: writer-sql, namespace: p15-07-db}
data:
  writer.sql: |
    INSERT INTO orders (customer_id, total_cents, total_eur_cents, status, created_at)
    SELECT (random() * 100000)::int, t, t * 92 / 100, 'new', clock_timestamp()
    FROM (SELECT (random() * 10000)::int AS t) AS s;
    \watch 0.05
YAML
kubectl rollout restart deployment/writer -n p15-07-db
kubectl rollout status deployment/writer -n p15-07-db --timeout=120s
```

<!-- gate: output -->
```text
ALTER TABLE
configmap/writer-sql configured
deployment.apps/writer restarted
# ...
deployment "writer" successfully rolled out
```

Before the backfill, 4,000,743 rows lack the new value and 15 rows written
by the new code have it:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT count(*) FILTER (WHERE total_eur_cents IS NULL) AS rows_to_backfill, count(*) FILTER (WHERE total_eur_cents IS NOT NULL) AS rows_written_by_new_code, max(id) FILTER (WHERE total_eur_cents IS NULL) AS last_old_row, pg_size_pretty(pg_table_size('orders')) AS table_size FROM orders"
```

<!-- gate: output -->
```text
 rows_to_backfill | rows_written_by_new_code | last_old_row | table_size 
------------------+--------------------------+--------------+------------
          4000743 |                       15 |      4000743 | 323 MB
(1 row)
```

The backfill is one `UPDATE` per id range of 500,000, each in its own
transaction because each is its own `psql -c`. The `IS NULL` test makes a
rerun safe. Eight batches are full and the ninth has 743 rows. The lab counts
the lock waits and checkpoints in the server log before and after:

```sh
LW0=$(kubectl logs -n p15-07-db deploy/postgres | grep -c 'still waiting'); CP0=$(kubectl logs -n p15-07-db deploy/postgres | grep -c 'checkpoint starting')
MAXID=$(kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT max(id) FROM orders WHERE total_eur_cents IS NULL")
for lo in $(seq 0 500000 "$MAXID"); do
  kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "UPDATE orders SET total_eur_cents = total_cents * 92 / 100 WHERE id > $lo AND id <= $lo + 500000 AND total_eur_cents IS NULL" | sed "s/^/batch from id $lo: /"
done
echo "lock waits logged during the backfill: $(( $(kubectl logs -n p15-07-db deploy/postgres | grep -c 'still waiting') - LW0 )); checkpoints started: $(( $(kubectl logs -n p15-07-db deploy/postgres | grep -c 'checkpoint starting') - CP0 ))"
# ... then the report row, as in 5b, from the writer's own timestamps
```

<!-- gate: output -->
```text
batch from id 0: UPDATE 500000
batch from id 500000: UPDATE 500000
# ...
batch from id 4000000: UPDATE 743
lock waits logged during the backfill: 0; checkpoints started: 4
    step     | seconds | writes | longest_gap_ms 
-------------+---------+--------+----------------
 5h backfill |   50.13 |    985 |           1096
(1 row)
```

The backfill took 50 s, the writer made 985 writes, and its longest gap was
1096 ms. The server logged no lock wait of one second or more during the run
(`log_lock_waits` logs a wait only after it passes `deadlock_timeout`, 1 s by
default, so a shorter wait would not appear), and four checkpoints
started. The lab does not show what caused the pause, and this page does not
claim a cause. Across five runs of the script the pause was 52, 149, 1064,
1096 and 1149 ms. Only runs 4 and 5 counted lock waits and checkpoints
(the earlier versions of the script did not), and both logged no lock wait
and four checkpoints. The recorded run is the fifth.

The table is larger afterwards. Every updated row left a dead version behind:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT count(*) FILTER (WHERE total_eur_cents IS NULL) AS rows_left_to_backfill, pg_size_pretty(pg_table_size('orders')) AS table_size, (SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname = 'orders') AS dead_row_versions FROM orders"
```

<!-- gate: output -->
```text
 rows_left_to_backfill | table_size | dead_row_versions 
-----------------------+------------+-------------------
                     0 | 615 MB     |           4000636
(1 row)
```

The table grew from 323 MB to 615 MB. A Pod's `/dev/shm` is 64 MB, and a
parallel `VACUUM` allocates shared memory for its workers. The lab runs it
with `PARALLEL 0`. A comment in the script says the vacuum failed here
without that option, and this transcript does not show the failure. It was
seen once, in an earlier run, as `could not resize shared memory segment ...
No space left on device`.

```sh
kubectl exec -n p15-07-db deploy/postgres -- df -h /dev/shm
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "VACUUM (ANALYZE, PARALLEL 0) orders"
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_size_pretty(pg_table_size('orders')) AS table_size, (SELECT n_dead_tup FROM pg_stat_user_tables WHERE relname = 'orders') AS dead_row_versions"
```

<!-- gate: output -->
```text
Filesystem                Size      Used Available Use% Mounted on
shm                      64.0M      1.0M     63.0M   2% /dev/shm
VACUUM
 table_size | dead_row_versions 
------------+-------------------
 615 MB     |                 0
(1 row)
```

The vacuum cleared the dead row versions, and the table stayed at 615 MB.

#### 5i: NOT NULL without a scan

A plain `SET NOT NULL` on an existing column scans the table under `ACCESS
EXCLUSIVE` ([`ALTER TABLE`][pg-altertable]). The lab runs it on `channel`,
the column from 5g, which has a default. The default does not skip the scan:
it took 0.41 s, and the writer made no writes in that window.

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
-- timing lines as in 5b, step name '5i plain set not null'
ALTER TABLE orders ALTER COLUMN channel SET NOT NULL;
SQL
```

<!-- gate: output -->
```text
ALTER TABLE
         step          | seconds | writes | longest_gap_ms 
-----------------------+---------+--------+----------------
 5i plain set not null |    0.41 |      0 |            445
```

The route that avoids the pause has four statements. `ADD CONSTRAINT ...
NOT VALID` adds a `CHECK` without scanning, and later writes are checked.
`VALIDATE CONSTRAINT` checks the old rows under a lock that does not stop
writes. Once a valid `CHECK` proves there are no NULLs, `SET NOT NULL` skips
its scan. Then the helper `CHECK` is dropped
([`ALTER TABLE`][pg-altertable]). The lab turns `\timing` on, so each
statement prints its time:

```sh
kubectl exec -i -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X <<'SQL'
\timing on
-- timing lines as in 5b, step name '5i check route'
ALTER TABLE orders ADD CONSTRAINT total_eur_not_null CHECK (total_eur_cents IS NOT NULL) NOT VALID;
SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'orders'::regclass AND contype = 'c';
ALTER TABLE orders VALIDATE CONSTRAINT total_eur_not_null;
SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'orders'::regclass AND contype = 'c';
ALTER TABLE orders ALTER COLUMN total_eur_cents SET NOT NULL;
ALTER TABLE orders DROP CONSTRAINT total_eur_not_null;
\timing off
SQL
```

<!-- gate: output -->
```text
ALTER TABLE
Time: 3.346 ms
      conname       | convalidated 
--------------------+--------------
 total_eur_not_null | f
# ...
ALTER TABLE
Time: 353.355 ms
      conname       | convalidated 
--------------------+--------------
 total_eur_not_null | t
(1 row)

Time: 0.380 ms
ALTER TABLE
Time: 0.787 ms
ALTER TABLE
Time: 2.198 ms
# ...
      step      | seconds | writes | longest_gap_ms 
----------------+---------+--------+----------------
 5i check route |    0.36 |      7 |             50
```

`convalidated` is `f` after `NOT VALID` and `t` after `VALIDATE`. The
`VALIDATE` took 353 ms, and the writer's longest gap was 50 ms, the same as
the baseline. `SET NOT NULL` took 0.79 ms, against 410 ms for the plain form,
because the scan was skipped. Postgres 18 can set the `NOT VALID` attribute on
a NOT NULL constraint itself ([release notes][pg18-notes]). The lab runs
Postgres 16, so it uses the `CHECK` route, and it did not run 17 or 18.

#### 5j: migrations as a Job before the rollout

The application role does not own the table, so it cannot run DDL. The lab
shows the refusal on purpose. It is why an init container that carries the
application's credentials cannot migrate:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U app -d shop -X -c "ALTER TABLE orders ADD COLUMN shipped_at timestamptz"
```

<!-- gate: output -->
```text
ERROR:  must be owner of table orders
command terminated with exit code 1
```

The migration runs as a Job, and only the Job's Pods carry the table owner's
credentials. The lab uses the `postgres` superuser for brevity. In production
use a dedicated migration role that owns the schema objects and has no other
rights. The lab keeps two scripts in a ConfigMap. `bare.sh` runs the change
and nothing else. `guarded.sh` takes an advisory lock, creates a
`schema_migrations` table if it is missing, and runs the change only if
version `0008` is not recorded. The lock lasts until the session ends, so a
second runner waits for the first. The script sets `lock_timeout` to 0
around the lock, and the reason is shown after the Job's result.

The change and the record of it run in one transaction (`BEGIN`, `ALTER
TABLE`, `INSERT INTO schema_migrations`, `COMMIT`). Without that, a Pod that
died between the two statements would leave the column with no version
recorded, and the rerun would fail on "column already exists", which is the
failure the guard is there to prevent. That works for `ALTER TABLE`, which is
transactional DDL. A statement that cannot run in a transaction, such as
`CREATE INDEX CONCURRENTLY` (5d), needs an idempotent form instead: `IF NOT
EXISTS`, and a check of `indisvalid` (5e) before the version counts as
recorded.

```sh
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: migrations, namespace: p15-07-db}
data:
  bare.sh: |
    psql -X -v ON_ERROR_STOP=1 -c "ALTER TABLE orders ADD COLUMN shipped_at timestamptz"
  guarded.sh: |
    psql -X -v ON_ERROR_STOP=1 <<'SQL'
    SELECT current_setting('lock_timeout') AS lt \gset
    SET lock_timeout = 0;
    SELECT pg_advisory_lock(15070);
    SET lock_timeout = :'lt';
    CREATE TABLE IF NOT EXISTS schema_migrations (version text PRIMARY KEY);
    SELECT NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '0008') AS todo \gset
    \if :todo
      BEGIN;
      ALTER TABLE orders ADD COLUMN packed_at timestamptz;
      INSERT INTO schema_migrations VALUES ('0008');
      COMMIT;
      \echo applied 0008
    \else
      \echo 0008 already applied, nothing to do
    \endif
    SQL
YAML
```

<!-- gate: output -->
```text
configmap/migrations created
```

The Job runs three indexed Pods. Three stand in for three replicas that
would each run an init container: the lab ran a Job, not a Deployment with
init containers. The manifest carries the baseline. `PGOPTIONS` sets
`lock_timeout` and `statement_timeout` for the migration's session only.
`backoffLimitPerIndex: 0` means a failed index is not retried, and
`activeDeadlineSeconds` ends the Job if it hangs. The lab writes it to
`$work/job.yaml`:

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: migrate-guarded, namespace: p15-07-db}
spec:
  completionMode: Indexed
  completions: 3          # three replicas, each of which would run an init container
  parallelism: 3
  backoffLimitPerIndex: 0
  activeDeadlineSeconds: 120
  template:
    metadata:
      labels: {app.kubernetes.io/name: migrate, app.kubernetes.io/component: db-client}
    spec:
      restartPolicy: Never
      serviceAccountName: db-client
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 70
        runAsGroup: 70
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93
          command: ["sh", "/migrations/guarded.sh"]
          env:
            - {name: PGHOST, value: postgres}
            - {name: PGDATABASE, value: shop}
            - {name: PGUSER, value: postgres}
            - {name: PGOPTIONS, value: "-c lock_timeout=3s -c statement_timeout=60s"}
            - name: PGPASSWORD
              valueFrom: {secretKeyRef: {name: pg-credentials, key: owner}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 32Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: migrations, mountPath: /migrations}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - name: migrations
          configMap: {name: migrations}
        - {name: tmp, emptyDir: {}}
```

First the unguarded script, run by all three Pods at once. The failure is
deliberate:

```sh
sed 's/migrate-guarded/migrate-bare/; s#/migrations/guarded.sh#/migrations/bare.sh#' "$work/job.yaml" | kubectl apply -f -
kubectl wait -n p15-07-db --for=condition=Failed job/migrate-bare --timeout=150s
kubectl get job migrate-bare -n p15-07-db -o jsonpath='succeeded={.status.succeeded} failed={.status.failed} completedIndexes={.status.completedIndexes} failedIndexes={.status.failedIndexes}{"\n"}'
kubectl logs -n p15-07-db -l job-name=migrate-bare --tail=2 | sort | uniq -c
```

<!-- gate: output -->
```text
job.batch/migrate-bare created
job.batch/migrate-bare condition met
succeeded=1 failed=2 completedIndexes=2 failedIndexes=0,1
      1 ALTER TABLE
      2 ERROR:  column "shipped_at" of relation "orders" already exists
```

One Pod migrated the table. The other two failed on a column the first had
just added, and with `backoffLimitPerIndex: 0` a failed index stays failed,
so the Job ends `Failed`. Then the guarded script, with the Job as written
above:

```sh
kubectl apply -f "$work/job.yaml"
kubectl wait -n p15-07-db --for=condition=Complete job/migrate-guarded --timeout=150s
kubectl get job migrate-guarded -n p15-07-db -o jsonpath='succeeded={.status.succeeded} failed={.status.failed} completedIndexes={.status.completedIndexes}{"\n"}'
kubectl logs -n p15-07-db -l job-name=migrate-guarded --tail=2 | sort | uniq -c
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT version FROM schema_migrations"
```

<!-- gate: output -->
```text
job.batch/migrate-guarded created
job.batch/migrate-guarded condition met
succeeded=3 failed= completedIndexes=0-2
      2 0008 already applied, nothing to do
      1 COMMIT
      2 NOTICE:  relation "schema_migrations" already exists, skipping
      1 applied 0008
 version 
---------
 0008
(1 row)
```

All three Pods succeeded. One applied the change and recorded it, and two
found it recorded, so `schema_migrations` holds one row. `--tail=2` keeps
only each Pod's last two lines, so the `COMMIT` and `NOTICE` lines are what
that cut left of the earlier steps, not a separate result.

The advisory lock is why a second runner waits, and `lock_timeout` limits
that wait too. The Job sets `lock_timeout=3s` for its session, and
a `pg_advisory_lock` call that waits longer than that is cancelled the same
way as a table lock. That is why `guarded.sh` sets the timeout to 0 before
the lock and puts the old value back after it. Runs 1 to 4 of the lab used a
`guarded.sh` without those two lines. They passed because the migration took
milliseconds, so no Pod waited long enough to fail. The next two commands
hold the lock for 8 s from one session and ask for it from another. The
first failure is deliberate:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_advisory_lock(15070), pg_sleep(8)" >/dev/null 2>&1 &
sleep 2
SECONDS=0
kubectl exec -n p15-07-db deploy/postgres -- env PGOPTIONS='-c lock_timeout=3s' psql -U postgres -d shop -X -v ON_ERROR_STOP=1 -c "SELECT pg_advisory_lock(15070)"
rc1=$?; s1=$SECONDS
echo "lock_timeout=3s: exit code $rc1 after $s1 s"
wait
```

<!-- gate: output -->
```text
ERROR:  canceling statement due to lock timeout
command terminated with exit code 1
lock_timeout=3s: exit code 1 after 3 s
```

With the timeout set to 0 for the wait, the same request waits for the
holder and gets the lock:

```sh
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -c "SELECT pg_advisory_lock(15070), pg_sleep(8)" >/dev/null 2>&1 &
sleep 2
SECONDS=0
kubectl exec -n p15-07-db deploy/postgres -- env PGOPTIONS='-c lock_timeout=3s' psql -U postgres -d shop -X -v ON_ERROR_STOP=1 -c "SET lock_timeout = 0" -c "SELECT pg_advisory_lock(15070)"
rc2=$?; s2=$SECONDS
echo "SET lock_timeout = 0 first: exit code $rc2 after $s2 s"
wait
```

<!-- gate: output -->
```text
SET
 pg_advisory_lock 
------------------
 
(1 row)

SET lock_timeout = 0 first: exit code 0 after 6 s
```

Without the fix, any migration that ran longer than 3 s would make every
waiting Pod fail, and with `backoffLimitPerIndex: 0` the Job would end
`Failed`. The other way to bound the wait is a retry loop around the lock.

#### 5k and 5l: the footprint, and the teardown

```sh
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
```

<!-- gate: output -->
```text
node container: 785.5MiB / 15.61GiB memory, 16.90% cpu
some avg10=0.00 avg60=0.00 avg300=0.00 total=178318
full avg10=0.00 avg60=0.00 avg300=0.00 total=177049
```

The node container used 786 MiB, and the host's memory pressure averages
were all zero. The next command reads the two Pods' cgroups, the database
size and the images the Pods run:

```sh
for d in postgres writer; do
  kubectl exec -n p15-07-db deploy/$d -- sh -c 'cat /sys/fs/cgroup/memory.current; grep -E "^(anon|file|shmem) " /sys/fs/cgroup/memory.stat' |
    awk -v n="$d" 'NR == 1 {printf "%s: %.0f MiB in the cgroup", n, $1 / 1048576} NR > 1 {printf ", %s %.0f MiB", $1, $2 / 1048576} END {print ""}'
done
kubectl exec -n p15-07-db deploy/postgres -- psql -U postgres -d shop -X -Atc "SELECT 'database size: ' || pg_size_pretty(pg_database_size('shop'))"
kubectl get pods -n p15-07-db -o jsonpath='{range .items[*]}{.spec.containers[0].image}{" uid="}{.spec.securityContext.runAsUser}{"\n"}{end}' | sort | uniq -c
```

<!-- gate: output -->
```text
postgres: 1016 MiB in the cgroup, anon 6 MiB, file 983 MiB, shmem 141 MiB
writer: 3 MiB in the cgroup, anon 1 MiB, file 0 MiB, shmem 0 MiB
database size: 1021 MB
      8 postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93 uid=70
```

Postgres read 1016 MiB against its 1 GiB limit. Almost all of that is the
`file` figure, 983 MiB, which includes the 141 MiB of shared memory
([cgroup v2][cgroup-v2]). Page cache that is not shared memory can be given
back, so the reading is not the memory Postgres needs. The writer used 3 MiB,
and the database was 1021 MB. The lab did not measure the peak disk use
during the rewrite and the backfill, only this end value. The data volume is
an `emptyDir` with a 3 Gi size limit. Step 5l deletes the namespace and
counts what is left:

```sh
kubectl delete namespace p15-07-db --wait=true
kubectl get ns --no-headers | grep -c '^p15-07-' || true
```

<!-- gate: output -->
```text
namespace "p15-07-db" deleted
0
```

## How it works under the hood

**The three layers, expressed mechanically.**

The **code** layer rolls back what's on the running Pods. Argo CD
syncs the revert commit; the manifests and the image reference from
that commit get applied; the Deployment / Rollout controller rolls Pods
to the old image. **Argo Rollouts** `abort` is faster than a
revert commit because the stable ReplicaSet is **already alive**: the
abort scales the canary RS to 0 and the stable to full count. **Helm
rollback** re-applies the chart's rendered manifests from the
previous release's stored Secret; the same Pod-roll semantics.

The **data** layer rolls back what's on disk. **CNPG PITR** stands up
a NEW cluster from a base backup + replays WAL up to the target
timestamp; the application is repointed at the new cluster. **S3
versioning** does not even copy data: deleting a delete-marker re-
exposes the previous object version. **Velero restore** re-applies
the Kubernetes objects in the backup and **separately** restores PV
data via CSI VolumeSnapshots (a Velero `--restore-volumes=true`
flag); the workloads come up against pre-restored disks.

The **config** layer rolls back what's in git. `git revert` creates a
new commit that undoes the bad PR's changes (NOT a `reset`:
`revert` preserves history). Argo CD's auto-sync picks up the new
commit and applies the diff (which is the inverse of the bad change).
Crossplane's twist: a `Composition` revision is immutable; `git
revert` makes a NEW revision; the existing XRs still reference the
old revision and must be patched to roll over to the reverted
revision.

**Why the three layers don't substitute for each other.** A code
rollback does not restore deleted rows. A data rollback does not
restore a deleted Deployment. A config rollback does not restore the
binary version on the Pods (it just restores the YAML that selects
the binary). The decision tree's value is forcing the on-call to
identify which layer the regression IS, not which one is fastest to
type. Picking the wrong layer is fast and ineffective; picking the
right layer is the rollback.

**The forward-compatible-schema discipline.** Every Bookstore Platform
migration ships in the **expand-contract** shape (see Diagram C). The
review standard requires:

- Migrations may add nullable columns (or columns with a non-volatile default),
  tables, and indexes, with care. Old code ignores new columns and
  tables, which is the compatibility the rule protects. The care is in
  how the change runs, per the PostgreSQL 16 docs:
  - A column with no default, or a non-volatile default, is a metadata
    change (measured in 5g; the table below shows the pause). A volatile
    default (for example `clock_timestamp()`) rewrites the whole table.
    `ALTER TABLE` takes an `ACCESS EXCLUSIVE` lock unless noted, so even a
    metadata-only `ADD COLUMN` waits behind long transactions. While it
    waits, the writes that arrive after it queue behind it. Step 5f measured
    that queue, and the locking page does not state it. Set `lock_timeout`.
  - A plain `CREATE INDEX` blocks inserts, updates and deletes on the
    table until the build finishes. Use `CREATE INDEX CONCURRENTLY`. It
    cannot run inside a transaction block, so the migration tool must run
    it outside its transaction. A failed build leaves an `INVALID`
    index, which you drop and build again (or rebuild with `REINDEX INDEX
    CONCURRENTLY`).
- Migrations may add NOT NULL constraints **only** when no row holds a
  NULL (the dual write or a default covers new rows, a backfill covers old
  ones), and only through the CHECK route. A plain `SET NOT NULL` scans the
  table under `ACCESS EXCLUSIVE`, and a default does not skip that scan: on
  the lab's 4M rows it stopped the writer for 0.41 s (step 5i). The route is
  `CHECK (col IS NOT NULL) NOT VALID`, then `VALIDATE CONSTRAINT`, then
  `SET NOT NULL`, which skips the scan, then drop the CHECK. The CHECK
  route removes the lock pause. It does not remove the rollback hazard.
  `SET NOT NULL` is a contract step: after it, a code version that omits
  the column (with no default) or writes NULL fails every `INSERT`, so a
  code rollback to the binary from before the dual write breaks. A default
  saves only the writer that omits the column, and it fills in the default
  value, not the value the new code would have computed. Run `SET NOT NULL`
  only after every code version you might roll back to writes the column
  (in 5h, after the dual-write rollout and the backfill). This is why the
  pre-flight check in the code-rollback runbook still stops on a `NOT NULL`
  in the migration diff.
- Migrations may NOT drop columns, drop tables, rename columns,
  change column types in a single deploy. Those changes are
  three-deploy sequences.

This list is a review standard, not a built check. No migration lint
exists in `examples/bookstore-platform/ci/`, so reviewers enforce it until a
check is added (a recommended control, not built here). A PR that breaks it
needs explicit sign-off from the platform team and the runbook in
`data-rollback-postgres-pitr.md` updated for the specific recovery
path. The discipline is **not** "never break the rule"; it's "every
break is a deliberate, audited decision".

**What each change locks, and what it did to the writer.** The lock modes
come from the PostgreSQL 16 docs ([`CREATE INDEX`][pg-createindex],
[`ALTER TABLE`][pg-altertable], [explicit locking][pg-locking]). The pauses
come from the recorded run of the lab (5c to 5i). A pause of 50 ms is the
writer's baseline.

| Change | Lock (docs) | Writer in the lab |
|---|---|---|
| `CREATE INDEX` | `SHARE` | 0 writes, pause 1839 ms |
| `CREATE INDEX CONCURRENTLY` | `SHARE UPDATE EXCLUSIVE` | 53 writes, pause 128 ms |
| `ADD COLUMN`, behind an 8 s reader | `ACCESS EXCLUSIVE` | pause 7922 ms |
| the same, `lock_timeout` 1 s | `ACCESS EXCLUSIVE` | gives up at 1.00 s, pause 1033 ms |
| `ADD COLUMN ... DEFAULT 'web'` | `ACCESS EXCLUSIVE`, no rewrite | pause 50 ms |
| `... DEFAULT clock_timestamp()` | `ACCESS EXCLUSIVE`, rewrites the table | pause 16173 ms |
| backfill, batches of 500,000 | `ROW EXCLUSIVE` per batch | pause 1096 ms, no lock wait of 1 s logged |
| `SET NOT NULL`, plain | `ACCESS EXCLUSIVE`, scans the table | 0 writes, pause 445 ms |
| `CHECK ... NOT VALID`, `VALIDATE`, `SET NOT NULL`, drop | `ACCESS EXCLUSIVE` for the short steps, `SHARE UPDATE EXCLUSIVE` for `VALIDATE` | 7 writes, pause 50 ms |

The cost of a build, a rewrite or a scan grows with the table, because each
reads every row. The lab's table is small, at 4M rows and 230 MB, so read
the pauses as a lower bound for a bigger one. The numbers also vary from run
to run. Across five runs of the script, the plain build stopped the writer
for 1.2 to 2.3 s and the volatile rewrite for 6.0 to 16.2 s. Runs 1 to 3
used earlier versions of the script (see the header), and this page quotes
the fifth run, the recorded one.

**The guard every migration carries.** Two settings keep a migration from
holding the table, and a third keeps other sessions from doing it.
`lock_timeout` makes a DDL statement give up instead of queueing behind a
long reader, and the migration then retries it. `statement_timeout` stops a
build or a backfill that runs too long. The lab's Job sets both with
`PGOPTIONS` (`lock_timeout=3s`, `statement_timeout=60s`), and 5e and 5f show
each one firing. `lock_timeout` also bounds the wait for an advisory lock,
so the wait that makes a second runner queue fails after 3 s unless the
script lifts the timeout around the lock (5j shows both). The lab retried by
hand in 5f. It did not build a retry loop with backoff, and the Job does
not retry a failed index (`backoffLimitPerIndex: 0`), so that loop belongs
in the migration runner. `idle_in_transaction_session_timeout` ends a
session that opened a transaction and went idle, since such a session keeps
its locks and can hold the queue open. Set the first two on the migration's
session or in `PGOPTIONS`, not in `postgresql.conf`: the docs do not
recommend a server-wide value for either ([client settings][pg-timeouts]).

`lock_timeout` is not safe for every statement, though. `CREATE INDEX
CONCURRENTLY` also waits for older transactions (5d), and `lock_timeout`
cancels it during that wait, which leaves an `INVALID` index. Reproduced on
the lab's `postgres:16.16-alpine` image outside the lab transcript: one
session held an open transaction that had inserted into the table, and
`SET lock_timeout = '1s'; CREATE INDEX CONCURRENTLY ...` failed with
"canceling statement due to lock timeout", after which `pg_index` showed
`indisvalid = f`. The lab's Job runs no concurrent build, so its
`PGOPTIONS` do not meet this. For a concurrent build, run `SET lock_timeout
= 0` before it and let `statement_timeout` bound it, and check `indisvalid`
after any timeout.

**Where the migration runs.** Run it once, before the rollout, as a Job and
not as an init container: N replicas would each run the change and race
([Part 01 ch.07](../01-core-workloads/07-jobs-and-cronjobs.md) covers the
Job, including Indexed Jobs and `backoffLimitPerIndex`). A hook runs it in
the release: the Argo CD `PreSync` hook ([Part 07
ch.04](../07-delivery/04-gitops-argocd.md), [hooks][argo-hooks]) or a Helm
`pre-upgrade` hook ([hooks][helm-hooks]). The Bookstore chart in [Part 07
ch.01](../07-delivery/01-packaging-helm.md) runs its `db-migrate` Job as a
`post-install` and `post-upgrade` hook, so it runs after the new objects
are applied. The `PreSync` and `pre-upgrade` forms give the
before-the-rollout order this page asks for. Neither was run here. What this lab adds is the
measured result of the unguarded Job against the guarded one (two of three
Pods failed), the owner credential that only the Job carries, because the
application's role cannot run DDL (5j), and the two timeouts in `PGOPTIONS`.
Take a backup before a rewrite ([Part 08
ch.02](../08-day-2-operations/02-backup-and-dr.md) and [Part 14
ch.14](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md)). The
order of the rollout itself is in [Part 15
ch.06](./06-progressive-delivery-in-production.md).

**Tools cited, not run.** Three projects handle these changes, and none of
them was run here. The lab used plain `psql`, an advisory lock and a Job.
[pgroll][pgroll] v0.16.3 (2026-09-08) does expand and contract with virtual
schemas, which are views over the real tables, on Postgres 14 and later.
[Atlas][atlas-apply] v1.4.0 (2026-11-17) tracks applied versions, takes an
advisory lock while it applies them, and has `--tx-mode` for the transaction
problem in 5d. [gh-ost][gh-ost] v1.1.11 (2026-08-17) is triggerless and for
MySQL only. The versions were read on 2026-12-21.

**Peak-traffic abort capacity planning.** The Bookstore Platform's
Rollout strategy keeps the stable RS at 100% throughout the canary
(the canary is **additive**, not replacing). The cluster therefore
needs spare capacity for the canary's share of replicas while the canary
runs. Cluster autoscaler + Karpenter cover this on EKS
(Part 14 ch.09); on resource-constrained kind clusters, the canary
is sized smaller. The capacity preserves the **abort safety**: an
abort doesn't scale up stable; stable is already at 100%.

## Production notes

> **In production:** **The forward-compatible-schema is the deepest
> rollback footgun.** A "we rolled back the code; the app crashed
> because it can't read the migrated schema" event is the most-cited
> production-rollback failure mode. The remedy is process: the
> expand-contract pattern; a CI migration lint (not built here, see the
> review standard above); the PR template
> that asks "is this rollback-safe?". Teams that ship this discipline
> earn confident rollbacks; teams that don't carry rollback as a
> brittle, fearful operation.

> **In production:** **The "rollback during peak" judgement call.**
> A regression noticed at 14:00 UTC (US peak); the choice is
> rollback-now (a brief capacity-shift brown-out) or hold-until-off-
> hours (hours of degraded service). The default: **rollback-now
> for any P0 / P1**; **hold-until-off-hours for P2 only**. The
> conservative move (rollback) tends to look reckless in the moment
> and correct in the postmortem; the reckless move (hold) tends to
> look reasonable in the moment and disastrous in the postmortem.

> **In production:** **Rollback drills monthly; the rollback runbooks
> are the most-drift-prone.** A code-rollback runbook from 90 days
> ago references an Argo CD version with a different `argocd app sync`
> flag set. A data-rollback runbook references a CNPG version with
> a different `Recovery` CR shape. The monthly DR drill ([Part 13
> ch.12](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md))
> rotates a rollback runbook in; each drill outputs a "did the
> runbook work?" verdict and an updated copy.

> **In production:** **The "we'll roll forward instead" anti-pattern.**
> The pressure during an incident is to ship a hotfix forward
> (a CI run, and the fix is "done") rather than roll back. Roll-forward feels
> productive; rollback feels like failure. **Discipline**: rollback
> first, always; the hotfix (if any) follows as a CLEAN PR after the
> regression is mitigated. The "rolled forward and the hotfix had
> its own bug" double-incident is the worst-case the discipline
> defends against.

> **In production:** **Argo CD auto-sync and rollback.** Self-heal reverts any
> change made outside Git, so a manual rollback in the cluster is undone
> within minutes. The rollback is therefore a revert commit that Argo CD
> syncs. Auto-sync is not paused for a rollback. If a sync has to stop (a
> bad revision keeps re-applying), the stop is itself a reviewed Git change
> to the Application, or the time-boxed, audited breakglass path in
> [Part 15 ch.09](09-hotfix-workflow-and-breakglass.md).

> **In production:** **A migration is a change on the write path, not a
> deploy step.** Give each DDL statement a `lock_timeout` and each build or
> backfill a `statement_timeout`, set on the migration's own session. Run it
> once, as a Job before the rollout, with the owner credential held only by
> that Job (a dedicated migration role in production, not the superuser the
> lab uses). The lab's metadata-only `ADD COLUMN` stopped the writer for 7.9 s
> behind an eight-second reader (5f), and a volatile default stopped it for
> 16.2 s (5g). The first did no work and still stalled the writer, because it
> waited for the lock.

> **In production:** **A backfill competes for I/O even when it takes no
> lock.** The lab's backfill logged no lock wait of one second or more, and
> the writer still paused for 1096 ms in the recorded run (52 to 1149 ms
> across five runs). Run it in batches, watch the writer's latency, and
> vacuum afterwards. The lab's
> batches had no pause between them, and a pause is the first thing to add.
> Expect the table not to shrink: it went from 323 MB to 615 MB and stayed
> there after the vacuum. A rewrite or a backfill also writes that volume to
> the WAL and ships it to every replica, so on a cluster with replicas watch
> replica lag (`pg_stat_replication`) and WAL volume, and pause between
> batches on lag, not only on writer latency. The lab has no replica and did
> not measure either; this is from the PostgreSQL documentation, not the run.

> **In production we did not build:** automated rollback-decision
> support (a controller that reads symptoms and recommends a layer):
> the failure mode of bad automated advice is worse than a slower
> manual decision; cross-layer atomic rollback (code + data + config
> in one command): each layer needs independent verification;
> application-tier "soft" rollback via Istio `VirtualService` weight
> shift: cache-invalidation and version-skew handling are too
> application-specific to bundle; and rollback-to-arbitrary-revision
> beyond Argo CD's history limit: for older revisions the procedure
> is `git checkout <SHA> + argocd app sync --revision <SHA>`,
> documented in the runbooks but not the default path.
>
> A migration lint in CI belongs to the same list (see the review standard
> above). [Atlas lint][atlas-lint] has PostgreSQL checks for these patterns:
> `PG101` (an index without `CONCURRENTLY`), `PG302` (a volatile default),
> `PG303` (a column made NOT NULL, which needs a full scan) and `PG305` (a
> `CHECK` that needs a full scan). Its page marks the `PG1xx` and `PG3xx`
> checks as Atlas Pro. No other lint tool was checked.

## Cited, not run

Steps 5a to 5l ran plain `psql`, an advisory lock and a Job on Postgres 16.16.
Items marked inline as not run or as measured here (the peak disk use, the
lock queue in 5f, the init container, the 17 and 18 releases) are not
repeated. These parts were not run, and each claim is cited:

- **pgroll, Atlas and gh-ost.** The facts about them (versions and what each
  does) come from their own pages, read on 2026-12-21: [pgroll][pgroll],
  [Atlas apply][atlas-apply] and [gh-ost][gh-ost]. The Atlas lint codes come
  from the [lint page][atlas-lint], which marks the `PG1xx` and `PG3xx`
  checks as Atlas Pro features.
- **`REINDEX INDEX CONCURRENTLY`.** The [`CREATE INDEX` page][pg-createindex]
  lists it as the other recovery from an `INVALID` index. The lab dropped and
  rebuilt the index with `DROP INDEX CONCURRENTLY` instead.
- **Argo CD `PreSync` and Helm `pre-upgrade` hooks.** The [Argo CD
  page][argo-hooks] and the [Helm page][helm-hooks] describe running the
  migration from a hook. The lab shows the Job pattern directly and ran
  neither hook.

## Quick Reference

```sh
# CODE: check the target digest first (any rollback that deploys an older one)
cosign verify --certificate-identity <SUBJECT> \
  --certificate-oidc-issuer <ISSUER> <IMAGE>@<DIGEST>
trivy image --ignore-unfixed --severity CRITICAL,HIGH --exit-code 1 \
  <IMAGE>@<DIGEST>

# CODE, Git: the revert PR is the rollback, and Argo CD syncs it
git checkout -b revert-<DESC> && git revert <BAD-SHA>

# CODE, Argo Rollouts, for an in-flight canary only
kubectl argo rollouts abort <ROLLOUT> -n <NS>
kubectl argo rollouts get   <ROLLOUT> -n <NS> -w       # verify

# A raw Helm release outside Argo CD breaks the Git-only rule. Treat it as an
# incident, and roll it back through its chart in Git.

# DATA: Postgres PITR (CNPG); the full procedure is in
# data-rollback-postgres-pitr.md
kubectl apply --dry-run=server -f recovery-cluster.yaml
# Watch:
kubectl -n cnpg-system get clusters <RECOVERED> -w

# DATA — S3 versioning
aws s3api list-object-versions --bucket <B> --prefix <K>
aws s3api delete-object --bucket <B> --key <K> --version-id <DELETE-MARKER-VERSION>

# DATA — Velero
velero restore create <NAME> --from-backup <BACKUP> --restore-volumes=true --wait

# CONFIG — git revert
git checkout -b revert-<DESC>
git revert <BAD-SHA>
git push origin revert-<DESC>
gh pr create
# After merge:
argocd app sync <APP> --prune
```

The schema changes (steps 5a to 5l). This is a list to look things up in, not
a script to run from the top. Each statement runs on its own, never inside a
transaction block:

```sh
psql -X <<'SQL'
SET lock_timeout = '1s';                  -- fail fast, then retry
ALTER TABLE orders ADD COLUMN note text;  -- catalog only, no rewrite
ALTER TABLE orders ADD COLUMN channel text DEFAULT 'web';  -- constant default
SET lock_timeout = 0;                     -- not for CONCURRENTLY: it waits for
SET statement_timeout = '10min';          -- older transactions; bound it here
CREATE INDEX CONCURRENTLY orders_customer_idx ON orders (customer_id);
SELECT indexrelid::regclass, indisvalid FROM pg_index
  WHERE indrelid = 'orders'::regclass;    -- every row must be t
DROP INDEX CONCURRENTLY orders_customer_idx;  -- if INVALID: drop, rebuild
RESET statement_timeout;
SET lock_timeout = '1s';
ALTER TABLE orders ADD CONSTRAINT c CHECK (col IS NOT NULL) NOT VALID;
ALTER TABLE orders VALIDATE CONSTRAINT c;
ALTER TABLE orders ALTER COLUMN col SET NOT NULL;   -- skips the scan
ALTER TABLE orders DROP CONSTRAINT c;
SQL
# Backfill: one UPDATE per id range, each in its own transaction
#   WHERE id > :lo AND id <= :lo + 500000 AND col IS NULL
# Job: completionMode: Indexed, backoffLimitPerIndex: 0,
#      activeDeadlineSeconds, PGOPTIONS with lock_timeout and statement_timeout
```

The runbooks live in `examples/bookstore-platform/rollback/`. The
decision tree is in `examples/bookstore-platform/rollback/README.md`.
Drill them monthly.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **The chapter calls the rollback layer choice (code / data / config) the on-call's "first 60 seconds." Why is picking the wrong layer often worse than not rolling back at all?**
    <details><summary>Show answer</summary>

    Picking the wrong layer compounds the incident. Examples from the chapter include reverting in Git when the bad change was a Kustomize patch: the rollback is a no-op, ops keep failing, the on-call wastes 20 minutes trying variants of the wrong tool. Reverting a commit when the bad change was a forward-only SQL migration: the binary rolls back to vN, but the schema is at vN+1, the old binary can't read the new schema, the service is fully down. Reverting in Git to undo a config change while the data-layer issue continues: the symptoms keep firing, the team's confidence drops, the next escalation is "we don't know what's wrong." The discipline: classify the symptom layer first, then execute the matched runbook; never spray multiple rollback tools at the symptom.

    </details>

2. **A code rollback's first step in the chapter's runbook is `git diff` on the migration directory. You inherit an incident where someone already reverted a commit on a service that had a forward-only `ALTER TABLE ... DROP COLUMN` migration. The pod CrashLoops with column-not-found errors. What's the recovery?**
    <details><summary>Show answer</summary>

    You're in the canonical "rollback when migration already ran" trap. The schema is at vN+1 (column dropped), the binary is at vN (expecting the column). Two options: (1) **roll forward**: re-deploy vN+1 binary (since it's compatible with the new schema) and accept the regression that caused the original rollback, while you build a fix; or (2) **data-layer rollback first**: restore the database from PITR or a Velero snapshot taken before the migration ran, then roll the binary back. Option 1 is fastest if vN+1's regression isn't catastrophic; option 2 is correct if vN+1's regression was data-corrupting. The chapter's discipline: the pre-flight `git diff` of the migration directory exists to prevent this exact situation: if the diff has `DROP` or `NOT NULL`, the runbook says "stop; data-layer rollback required first."

    </details>

3. **A canary catches a regression at 50%. The on-call has two options: abort immediately (capacity event as stable scales up) or hold and observe. What's the chapter's stance, and what's the prevention?**
    <details><summary>Show answer</summary>

    Abort immediately is the safe move; hold-and-observe is "usually a postmortem with the action item 'we should have rolled back immediately.'" The capacity-event risk is real. If stable was scaled down to 50% to make room for the canary, scaling back up to 100% is a sudden burst. The chapter's prevention: keep stable RS at 100% during canary (`maxUnavailable: 0`), making the canary purely *additive*. The catalog Rollout in the example tree uses this pattern: the canary is extra capacity, not a replacement; aborting at 50% just scales the canary RS to zero without touching stable. The trade-off: spare capacity for the canary, in exchange for an abort that is instant and moves no traffic onto a scaling stable.

    </details>

4. **The chapter says "a rollback is not a victory; it's a debt to repay." What's the discipline that turns a rollback into a complete operation rather than a partial fix?**
    <details><summary>Show answer</summary>

    Every rollback opens a ticket; the ticket is owned by a specific engineer; the forward fix (the same change, without the regression) ships within the same sprint as the rollback. Skipping the forward fix means: (1) the team has the same release blocked indefinitely; (2) velocity drops because each new attempt at the change feels riskier; (3) pressure to skip the next canary builds because "canary slows us down." The complete operation is rollback → postmortem with action items → forward fix → re-deploy with stricter analysis → verify. The chapter's mantra: rollback restores function; it does not restore time. Customer trust, lost orders, the on-call's sleep: none of those are rolled back. The forward-fix is what pays the debt.

    </details>

5. **Hands-on extension: apply a Helm chart that overrides a Deployment's `resources.limits.memory` to `64Mi` (intentionally too low). Roll it out, watch pods OOMKill, then practice the config-layer rollback runbook.**
    <details><summary>What you should see</summary>

    Pods start, immediately get OOMKilled, restart, OOMKill, enter CrashLoopBackOff. The symptom: code is fine, data is fine, *config* changed. That is the wrong layer for a digest rollback, because the values lived in Git. The right tool: `git revert <BAD-SHA>` in the GitOps repo + Argo CD sync. RTO measured from "PR opens" to "pods stable" should be 2-10 minutes (the PR review is the bottleneck; drill it on a non-prod cluster to remove friction). The lesson: the symptom (CrashLoop) doesn't tell you the layer; the *change* that introduced it does. Always check what changed in the last 30 minutes before picking the rollback tool.

    </details>

6. **The on-call wants to roll back to last week's digest. `cosign verify`
   passes for it, and `trivy image --ignore-unfixed` reports a fixable
   CRITICAL CVE that the current digest does not have. Should the rollback
   go ahead?**
    <details><summary>Show answer</summary>

    Not as it stands. A valid signature shows that the expected workflow built
    the digest. It says nothing about what the digest contains, so the rollback
    would put a known CVE back into service. Stop it. Flip the flag behind the
    regression if one exists, or roll forward to a patched digest that the same
    workflow built and signed. Record the decision in the incident. If the team
    accepts the CVE for a rollback anyway, that is a security decision with an
    owner and an expiry, and it goes in the postmortem.

    </details>

7. **A plain `CREATE INDEX` on a 4M-row table stopped the writer for 1.8 s
   in the lab. What changes with `CONCURRENTLY`, what does it cost, and how
   does a migration tool that wraps each file in a transaction break it?**
    <details><summary>Show answer</summary>

    `CONCURRENTLY` takes `SHARE UPDATE EXCLUSIVE` where a plain build takes
    `SHARE`, so writes keep going. In the lab the writer made 53 writes during
    a 2.73 s build, and its longest gap was 128 ms. The cost: the build scans
    the table twice, it waits before each scan for transactions that have
    modified the table and after the second scan for any transaction whose
    snapshot is older than that scan (a long reader or an idle-in-transaction
    session can stall the end of the build while writers go on), and it takes
    longer than the plain build (2.73 s against 1.80 s here). If
    it fails, it leaves an `INVALID` index. Queries ignore that index, but
    writes still pay for it, so check `indisvalid`, then drop the index and
    build it again. A tool that wraps the file in `BEGIN` and `COMMIT` breaks
    the build with "CREATE INDEX CONCURRENTLY cannot run inside a transaction
    block". The file needs a no-transaction mode.

    </details>

8. **An `ALTER TABLE ... ADD COLUMN` with no default stopped the writer for
   7.9 s in the lab. Why, and what stops that?**
    <details><summary>Show answer</summary>

    The change is metadata only, but it takes `ACCESS EXCLUSIVE`. It waited
    behind a reader that ran for eight seconds, and the writer's inserts
    queued behind the `ALTER TABLE`. (The lab measured that queue. The Postgres
    locking page does not describe it.) Set `lock_timeout`, 1 s in the lab, so
    the change gives up while the reader is still running. The writer paused
    for 1033 ms that time. Then retry once the reader has finished. Also find
    the long transaction before the migration starts. A session that sits idle
    in a transaction keeps its locks, which is what
    `idle_in_transaction_session_timeout` is for.

    </details>

## Further reading

- **[Argo CD docs: auto-sync](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/)**:
  how auto-sync is switched off and on, which the rollback steps depend on.
- **[`kubectl argo rollouts abort`](https://github.com/argoproj/argo-rollouts/blob/master/docs/generated/kubectl-argo-rollouts/kubectl-argo-rollouts_abort.md)**:
  reverts the steps and keeps the new version in `spec.template`, so a Git
  revert must follow it.
- **[Helm docs: `helm rollback`](https://helm.sh/docs/helm/helm_rollback/)**:
  the release ledger + rollback semantics + the CRDs-not-rolled-back
  footgun.
- **[CloudNativePG: "Recovery"](https://cloudnative-pg.io/docs/current/recovery)**:
  recovery as a bootstrap method, the `recoveryTarget` options, and the
  deprecation of native Barman Cloud in 1.26.
- **[Velero: "Restore"](https://velero.io/docs/main/restore-reference/)**:
  restore flags, including the resource filters and volume restore.
- **[Google SRE Book ch.16: "Tracking Outages"](https://sre.google/sre-book/tracking-outages/)**:
  the postmortem-after-rollback discipline this chapter assumes.
- **[Martin Fowler: "Parallel Change" (expand-contract)](https://martinfowler.com/bliki/ParallelChange.html)**:
  the schema-migration pattern that makes rollback safe.
- **[PostgreSQL 16: `CREATE INDEX`][pg-createindex]**: the lock each form
  takes, `CONCURRENTLY` and transactions, and the `INVALID` index.
- **[PostgreSQL 16: `ALTER TABLE`][pg-altertable]**: which forms rewrite the
  table, `NOT VALID`, and `SET NOT NULL` with a `CHECK`.
- **[PostgreSQL 16: Explicit Locking][pg-locking]**: the table lock modes that
  the lock table in 5c shows.
- **[Kubernetes: Jobs][k8s-jobs]**: Indexed Jobs and `backoffLimitPerIndex`,
  which set how the migration Pods fail.
- **[Atlas: `migrate apply`][atlas-apply]**: the revisions table, the
  advisory lock, and `--tx-mode`.
- **[pgroll README][pgroll]**: expand and contract with virtual schemas for
  Postgres 14 and later.

[pg-createindex]: https://www.postgresql.org/docs/16/sql-createindex.html
[pg-altertable]: https://www.postgresql.org/docs/16/sql-altertable.html
[pg-locking]: https://www.postgresql.org/docs/16/explicit-locking.html
[pg-timeouts]: https://www.postgresql.org/docs/16/runtime-config-client.html
[pg18-notes]: https://www.postgresql.org/docs/18/release-18.html
[k8s-jobs]: https://kubernetes.io/docs/concepts/workloads/controllers/job/
[atlas-apply]: https://atlasgo.io/versioned/apply
[atlas-lint]: https://atlasgo.io/lint/analyzers
[pgroll]: https://github.com/xataio/pgroll
[gh-ost]: https://github.com/github/gh-ost
[argo-hooks]: https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/
[helm-hooks]: https://helm.sh/docs/topics/charts_hooks/
[cgroup-v2]: https://docs.kernel.org/admin-guide/cgroup-v2.html
