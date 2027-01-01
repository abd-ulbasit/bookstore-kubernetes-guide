# 15.09: Hotfix workflow and breakglass

> The **emergency lane**: when [ch.02](02-application-cicd-pipelines.md)'s
> normal CI/CD pipeline (lint → test → scan → cosign sign → push →
> Argo CD sync) is too slow to mitigate a P0, you need a fast path
> that ships in 5-15 minutes. The discipline: branch-protection bypass
> via repo admin; CI **fast-path** that keeps `scan` but skips the
> slow integration suite; a **breakglass IAM role** with broad admin,
> a 1-hour session, and an audit trail it cannot switch off;
> **post-incident
> cleanup** (rotate credentials, drift-check Terraform, review
> CloudTrail) within 24 hours; postmortem within 48 hours. The
> "hotfix became normal" anti-pattern and why the team's quarterly
> review counts hotfix PRs by author.

**Estimated time:** ~30 min read · ~60 min hands-on for steps 0 to 8, plus
~15 min for the scripted kind lab in 8a to 8k

**Prerequisites:** [Part 15 ch.02](./02-application-cicd-pipelines.md): normal-flow CI you'll fast-path around · [Part 15 ch.07](./07-rollback-playbook.md): rollback is the alternative when hotfix is wrong · [Part 14 ch.13](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md): runtime audit trail that backstops breakglass · [Part 05 ch.01](../05-security/01-authn-authz-rbac.md): RBAC roles and bindings, which the cluster-side grant is made of · [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md): the API server audit log · [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): a kind cluster

**Lab tier:** steps 0 to 8 describe AWS, GitHub and Vault and are
illustrative: nothing in them ran. Steps 8a to 8k are tier A, a kind cluster
that the script builds for itself (one node, Kubernetes v1.37.0), and run
only against a cluster you own. The script is
[`labs/15-09-breakglass.sh`](../examples/security-lab/labs/15-09-breakglass.sh)
and the recording is
[`evidence/15-09.txt`](../examples/security-lab/evidence/15-09.txt). It ran on
a GitHub Actions runner (4 vCPU) with kind v0.33.0 and kubectl v1.37.2, in
about 14 minutes: [run
48720636411](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48720636411).
The script needs docker, kind, kubectl, jq, openssl and GNU `date`. It stops
at the start if `date -d` does not work, as on macOS, where you install
coreutils and put `gdate` first. It refuses to start if the cluster
`p15-09-audit` or a `p15-09-*` namespace already exists, because its cleanup
deletes both. It waits ten minutes for the credentials to expire, because
ten minutes is the shortest lifetime the API allows. Run 1 failed one check:
the token was still accepted shortly after its `exp`, because the API server
allows one minute of leeway. The script was changed to probe the token
twice, and run 2 passed. Run 3 added the default-deny NetworkPolicy of
step 8a and the `date` check. Run 4, the recording, builds the CSR of step
8e with `jq`. Runs 3 and 4 passed with 13 checks and 0 failed.

**You'll know after this:**

- configure a CI fast-path that keeps `scan` but skips the slow integration
  suite for P0 mitigation in 5-15 minutes
- design a breakglass IAM role with broad admin, a 1-hour session, and an audit
  trail it cannot switch off
- execute the post-incident cleanup checklist (rotate credentials, drift-check
  Terraform, review CloudTrail) within 24 hours
- write the hotfix postmortem within 48 hours and surface the root cause that
  needed the hotfix
- measure the "hotfix became normal" anti-pattern via quarterly
  hotfix-PR-by-author review
- grant a Kubernetes break-glass identity whose binding and credential both end,
  and show the use in the audit log

<!-- tags: hotfix, incident-response, security, day-2, ci-cd -->

## Why this exists

[ch.02](02-application-cicd-pipelines.md) shipped the normal-flow
CI/CD pipeline for the Bookstore Go services: lint, unit tests,
integration tests, Trivy scan, cosign sign, push to ECR, Argo CD
sync. End to end, that takes tens of minutes. That is **the right speed for the
99% case**: every change reviewed, every test green, every signed
image traceable to a SHA.

A **P0 incident** is the 1% case. Production is down for ≥ 50% of
customers; or data loss; or safety/regulatory. The clock starts when
the page fires. The team's options:

1. **Rollback** ([ch.07](07-rollback-playbook.md)): 2-5 minutes for
   code; the right choice when a rollback target exists.
2. **Flag flip** ([ch.08](08-feature-flags-and-dark-launches.md)):
   as fast as your flag delivery (measured in 15.08); the right
   choice when the regression is flag-gated.
3. **Hotfix forward**: required when neither of the above works
   (the fix is a forward change; no rollback target; not flag-gated).

This chapter is the **third path**. It is **deliberately uncomfortable**:
it bypasses the gates the team set up for good reasons; it consumes
audit-trail debt that must be paid back; it accumulates technical
debt that must be cleaned up. The discomfort is the **feature**:
the right shape for an emergency lane is one the team chooses NOT
to use 99% of the time.

> **In production:** Without a documented hotfix workflow, P0
> incidents either (a) get hotfixed informally (engineers SSH-into
> CI runners, force-pushes happen, audit trails go dark, secrets
> rotate out of band), or (b) drag on for hours while the normal
> pipeline runs. Both outcomes hurt; the right answer is a
> **disciplined emergency lane** that ships fast AND preserves the
> audit trail AND is followed by mandatory cleanup.

## Mental model

**The hotfix workflow is the slowest acceptable emergency lane. It is
SLOWER than rollback (which is < 5 min); it is SLOWER than flag flip
(as fast as your flag delivery, measured in 15.08); it is FASTER than
normal CI (which is > 25 min) because it drops the slowest gates while keeping
the safety-critical ones. Every gate dropped is named; every drop is justified; every
drop is restored on the cleanup PR.**

- **The four-gate decision.** A P0 incident triggers four
  sequential questions:
  1. **Could a flag flip mitigate?** → Use flag flip ([ch.08](08-feature-flags-and-dark-launches.md)); as fast as your flag delivery. No hotfix.
  2. **Could a rollback mitigate?** → Use rollback ([ch.07](07-rollback-playbook.md)); 2-5 minutes. No hotfix.
  3. **Is the fix small + known?** → Hotfix lane. Continue.
  4. **Is the fix unknown?** → Open the alert runbook; this is still
     the diagnose phase, not the mitigate phase.
- **The CI fast-path.** The normal pipeline takes tens of minutes; the
  fast-path drops the slow gates. The timings here are illustrative, so
  measure your own pipeline:
  - **KEPT**: lint (gofmt; 30s), unit tests for the changed package
    only (2 min), Trivy scan (1 min) on the pull request, and build +
    cosign sign + push (3 min) after the merge, from the merge commit
    (see How it works). The scan is the non-negotiable: a hotfix that ships
    a CVE is a security event in addition to the original incident.
  - **DROPPED**: full integration test suite (15 min); E2E browser
    tests (10 min); performance regression tests (5 min); soak
    tests. These re-run on the cleanup PR.
  If the scan flags a false positive, fix the scanner configuration or
  its allowlist, then re-run the fast-path. Skipping the scan is a
  security event of its own: a hotfix that ships a CVE adds a second
  incident to the first.
- **Branch-protection bypass.** Main requires a review and passing
  status checks. `gh pr merge --admin` merges past those requirements.
  GitHub's protected-branch rules do not bind repository admins unless
  the rule has "Do not allow bypassing the above settings" turned on.
  Without that setting, every admin can admin-merge, and a bypass list
  does not narrow it. The enforced form is that setting (or a ruleset
  with the same effect), with only `@platform-admins` as bypass actors.
  Each admin merge should post to `#bookstore-platform-audit`. The
  **approver** named in the Slack declaration is a convention: nothing
  in GitHub checks it, and the audit channel is where a missing approver
  shows.
- **The breakglass IAM role.** Some hotfixes need AWS permissions
  beyond the standard platform-engineer role (an IRSA lockout; a
  Crossplane controller in a bad state; a need to delete a
  managed resource via the AWS API directly). The breakglass role:
  - **Broad, not full, admin.** Service access on the platform's
    services (EC2, EKS, S3 under the platform's bucket prefix, RDS,
    KMS without key deletion, Route 53, CloudWatch, Secrets Manager),
    in the platform's regions. IAM is read-only, apart from repairing
    platform roles and deactivating leaked keys. Creating a lasting
    identity is denied: IAM users, access keys, login profiles, roles,
    policies, identity providers, and EKS access entries and pod
    identity associations.
  - **One-hour session behind a Vault login.** The human logs in to
    Vault with MFA at the identity provider. Vault's AWS secrets engine
    then calls `sts:AssumeRole` and returns credentials that expire
    after one hour; the role is unusable until reassumed. A Vault
    outage takes this path down too. [Part 15 ch.05](05-production-secrets-vault-eso.md)
    covers what synced Secrets do meanwhile. The fallback for Vault
    itself is an offline procedure the organisation owns, and this
    guide does not ship one.
  - **Audit-trail-protected.** Explicit Deny on CloudTrail management
    (`DenyCloudTrailManagement`), on Organizations and billing, and on
    deleting, overwriting or reconfiguring the objects and buckets of the
    audit and backup stores (`DenyDestroyAuditedResources` and
    `DenyTamperingWithAuditAndBackupObjects`). An explicit Deny overrides
    any Allow, so the session cannot alter the audit log or the backups
    that a recovery would need. This Deny is the most important line in
    the policy: without it the postmortem becomes archaeology.
  - **Residual risk the policy does not close.** Two changes to the
    existing `bookstore-platform-*` roles stay allowed:
    `iam:AttachRolePolicy` (any managed policy except AdministratorAccess,
    IAMFullAccess and PowerUserAccess) and `iam:UpdateAssumeRolePolicy`.
    Repairing a locked-out platform role needs both. Either one outlives
    the one-hour session: an attached policy stays attached, and a changed
    trust policy can let an outside principal assume the role. So the
    session does not guarantee that its effects end with it. The 24-hour
    review checks every such CloudTrail event, and that review is the
    control here, not the policy.
  - **Alert on use.** Each assumption should page on-call and post to
    `#bookstore-platform-audit`. The guide does not ship the rule that
    does this.
- **Post-incident cleanup (within 24 hours).** Every hotfix
  accumulates **three kinds of debt**:
  - **Test debt**: the test that would have caught the bug. The
    cleanup PR adds it.
  - **Audit debt**: the CloudTrail log for the breakglass session
    must be reviewed; any unexpected actions investigated; secrets
    touched must be rotated
    ([Part 15 ch.05](05-production-secrets-vault-eso.md)).
  - **Terraform drift debt**: the breakglass session may have
    created resources outside Terraform. The drift-check
    ([Part 14 ch.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md))
    either imports them or deletes them.
- **Postmortem (within 48 hours).** Standard postmortem template
  ([Part 13 ch.12](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md))
  + hotfix-specific sections:
  - Why was a hotfix needed? (the answer "CI was slow" is **not** a
    root cause; the root cause is the test gap that let the bug
    through.)
  - Could the incident have been a rollback / flag flip?
  - Was the breakglass role used? (If yes: cleanup checklist
    completed?)
  - What changes prevent the next occurrence?
- **The quarterly review.** The team's quarterly review counts:
  - Hotfix PRs per author (the thresholds are examples; set your own).
    > 4 per quarter is a code-yellow
    conversation. > 8 is a code-red conversation about pipeline
    speed / process gaps.
  - Breakglass assumptions per quarter. The target is **zero**;
    > 2 means the standard role has a gap; the fix is a Terraform
    PR adding the missing permissions.

The trap to keep in view: **the hotfix lane is the path of least
resistance**. A team that hits friction on the normal pipeline (slow
tests; flaky CI; strict review process) will pressure-test the
hotfix lane until "hotfix" is the default. The defence is **the
quarterly review with named numbers**: a team whose hotfix-PR rate
is rising knows something is wrong, even when no individual hotfix
felt wrong.

> **In production:** A team that ships > 1 hotfix per week has a CI
> investment problem, not a hotfix workflow problem. The fix is
> unsexy: parallelise tests, cache dependencies, remove flakes,
> shorten the integration suite. The hotfix workflow is the
> **escape hatch**, not the highway; if it becomes the highway, the
> team has lost the discipline that makes the highway safe.

## Threats and controls

| Threat | Control in this chapter | Deeper |
|---|---|---|
| An emergency change skips review and checks, or reaches the cluster outside Git | The fast-path keeps lint, unit tests, the scan, and the build and signing from the merge commit. An admin merge is limited to the bypass list and posts to the audit channel; the named approver is a convention. The cleanup PR restores the dropped gates in Git | [Part 15 ch.01](01-pr-to-production-lifecycle.md) for Git as the only write path; [ch.02](02-application-cicd-pipelines.md) for the pipeline |
| Standing admin: a role or binding that is always on | AWS: the breakglass role is reached only through a Vault login with MFA, for one hour. Kubernetes: `bookstore-platform-admin` is a standing grant, and a standing `cluster-admin` binding is the anti-pattern. A time-limited grant is built in [steps 8a to 8k](#break-glass-inside-the-cluster-a-grant-that-expires-kind): a Role-scoped binding plus a ten-minute token or certificate, removed by a sweep | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) for RBAC; [Part 13 ch.04](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md) for the Keycloak groups |
| The session tampers with the audit trail, or its use goes unnoticed | An explicit Deny on CloudTrail management, Organizations and the audit and backup stores; IAM and EKS persistence denied; the 24-hour CloudTrail review. Gap: this guide ships no alert on assumption, so use is found by the review, not in real time. In the cluster, the use is in the API server audit log (steps 8f and 8i), with the same gap: no alert on first use | [Part 14 ch.13](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md) for runtime audit; [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md) for the audit log |
| Debt outlives the session: ghost identities, drifted resources, secrets it saw | The 24-hour cleanup: CloudTrail review, rotation, drift check. Session credentials expire by themselves. In the cluster, expiry leaves the RoleBinding behind, so the sweep in step 8j removes it | [Part 15 ch.05](05-production-secrets-vault-eso.md) for rotation; [Part 14 ch.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) for drift |

## Diagrams

### Diagram A: the four-gate decision tree (Mermaid)

```mermaid
flowchart TD
    p0["P0 INCIDENT FIRES"]
    g1{"Could a feature-flag<br/>flip mitigate?<br/>(ch.08)"}
    g2{"Could a rollback<br/>mitigate? (ch.07)"}
    g3{"Is the fix<br/>small + KNOWN?"}
    flag["FLAG FLIP<br/>(delivery delay)"]
    rb["ROLLBACK<br/>(2-5m)"]
    hotfix["HOTFIX LANE<br/>(5-15m)"]
    diag["DIAGNOSE PHASE;<br/>open alert runbook"]

    p0 --> g1
    g1 -->|"yes"| flag
    g1 -->|"no"| g2
    g2 -->|"yes"| rb
    g2 -->|"no"| g3
    g3 -->|"yes"| hotfix
    g3 -->|"no"| diag

    flag -.->|"postmortem in 48h"| pm["Postmortem"]
    rb   -.->|"postmortem in 48h"| pm
    hotfix -.->|"cleanup in 24h;<br/>postmortem in 48h"| pm
```

### Diagram B: the hotfix CI fast-path vs normal flow (ASCII)

Timings are illustrative, not measured.

```text
NORMAL FLOW (~30 min)                 HOTFIX FAST-PATH (~6 min)
─────────────────────────             ───────────────────────────────────────
1. lint              30s     KEPT     lint              30s   (on the PR)
2. unit tests        3m      KEPT     unit (changed pkg) 2m   (on the PR)
3. integration tests 15m     DROPPED  ─
4. E2E tests         10m     DROPPED  ─
5. perf regression   5m      DROPPED  ─
6. Trivy scan        1m      KEPT     Trivy scan         1m   (on the PR)
   ── admin merge: branch protection bypassed, audited ──
7. build             1m      KEPT     build              1m   (merge commit)
8. cosign sign       30s     KEPT     cosign sign        30s
9. push to ECR       1m      KEPT     push to ECR        1m
10. GitOps PR        -       KEPT     digest-bump PR     20s  (approver merges)
11. Argo CD sync     1m      KEPT     Argo CD sync       1m   (on GitOps merge)
─────────────────────────             ───────────────────────────────────────
TOTAL: ~30 min                        TOTAL: ~6 min (illustrative)

RE-RUN on the cleanup PR (within 24h):
  3. integration tests
  4. E2E tests
  5. perf regression
```

### Diagram C: the breakglass session lifecycle (Mermaid)

```mermaid
flowchart LR
    p0["P0: standard role<br/>insufficient"]
    declare["Declare in Slack:<br/>approver named;<br/>cleanup-owner named"]
    assume["Vault login with MFA;<br/>STS credentials,<br/>1-hour TTL"]
    work["Responder works<br/>the incident;<br/>side-channel log<br/>in Slack thread"]
    expire["TTL expires;<br/>credentials expire"]
    cleanup["Cleanup (24h):<br/>verify expiry;<br/>CloudTrail audit;<br/>rotate secrets;<br/>Terraform drift check"]
    pm["Postmortem (48h):<br/>includes breakglass<br/>sections"]
    fix["Action item:<br/>Terraform PR to extend<br/>standard role"]

    p0 --> declare --> assume --> work --> expire --> cleanup --> pm --> fix
```

## Hands-on with the Bookstore Platform

**Placeholders.** Fill in these words before you run a command that holds
them. `<PR_NUMBER>` and `<CLEANUP_PR>` are the numbers of the hotfix and
cleanup pull requests, and `<PR>` is the same as the first. `<RUN_ID>` is the
run ID that `gh run list` prints. `<TRAIL_NAME>` is the name of your
CloudTrail trail, and `<TERRAFORM_DIR>` is your Terraform root, which in this
guide is `examples/bookstore-platform/terraform`. `<APP>` is the Argo CD
application that you sync.

We walk through a simulated P0 hotfix end-to-end: declaration, fix,
fast-path CI, admin merge, Argo CD sync, verification, cleanup,
postmortem. Then we exercise the breakglass role in a dev account.
Assuming it in production is for real incidents, not drills. Steps 8a to 8k
then build the counterpart inside Kubernetes, on a kind cluster.

**Steps 0 to 8 were not run for this guide.** They need the
platform's GitHub, Argo CD, Vault and AWS accounts, which the guide does
not provision. Treat the commands as reference and the output as
illustrative. Steps 8a to 8k were run, and their output is a recording. The
upstream references are in Further reading.

### 0. Prerequisites: fast-path CI workflow, Vault AWS secrets engine, audit channel

```sh
# The fast-path workflow lives in the bookstore-platform repo:
# The fast-path lives in the platform's repo. The normal pipeline is
# ch.02; the fast-path is its stripped-down sibling (see How it works).
ls .github/workflows/hotfix-fastpath.yml

# Log in to Vault with the MFA-enforcing method first. Then check the
# AWS secrets engine's lease settings and the breakglass role:
vault read aws/config/lease
# Illustrative output:
#   lease       1h
#   lease_max   4h

vault read aws/roles/breakglass-emergency
# Illustrative: role_arns [arn:aws:iam::123456789012:role/breakglass-emergency]

# Slack channels:
# #bookstore-platform-status  -- declarations + customer comm
# #bookstore-platform-audit   -- admin merges + breakglass events
```

### 1. Declare the hotfix

```sh
# In #bookstore-platform-status:
cat <<EOF
DECLARING HOTFIX — INC-2026-05-20-001 P0
  Symptom: catalog 500s on every search for tenants with
           pagination_size > 50 (regression in v1.5.1)
  Approver: @alice (SRE Lead)
  Cleanup-owner: @bob (catalog tech-lead)
  Expected merge ETA: HH:MM+10 UTC
EOF
```

### 2. Write the fix

```sh
# Branch off main; ONE concern; the smallest possible diff.
git checkout -b hotfix/INC-2026-05-20-001-catalog-pagination

# Edit internal/search/service.go by hand: add a nil-check before the
# dereference. The shape of the change:
#   if len(opts.SortKeys) == 0 {
#       opts.SortKeys = []string{"score"}
#   }

git diff
git commit -m "hotfix(catalog): nil-deref on missing SortKeys

INC-2026-05-20-001
approver: @alice
cleanup: @bob will open follow-up PR within 24h."
git push origin hotfix/INC-2026-05-20-001-catalog-pagination
```

### 3. Open the PR + label as hotfix

```sh
gh pr create \
  --title "HOTFIX: INC-2026-05-20-001 catalog nil-deref on missing SortKeys" \
  --body "P0 incident.
Approver: @alice
Cleanup-owner: @bob
Cleanup PR: <follows within 24h>
Postmortem: <follows within 48h>

Smallest possible fix; single-line nil-check before deref."

# Adding the `hotfix` label runs the checks job of the fast-path workflow.
# It builds nothing and pushes nothing: a pull request gets no OIDC token.
gh pr edit <PR_NUMBER> --add-label hotfix

# Watch the checks:
gh pr checks <PR_NUMBER> --watch
# Illustrative output:
# lint                        pass    25s
# unit-changed-package        pass    1m45s
# trivy-scan                  pass    52s
# Total: about three minutes. The image is built after the merge.
```

### 4. Admin-merge, build from the merge commit, then GitOps and sync

```sh
# The approver named in the declaration (@alice here) does the merge:
gh pr merge <PR_NUMBER> --admin --squash
# Illustrative: the audit channel shows a line such as
#   "@alice merged PR #4321 (HOTFIX:...) via admin bypass"

# The merge starts the build job on main. It builds, signs and pushes the
# image from the merge commit, then opens a digest-bump PR in the GitOps
# repository. Find the run and watch it:
gh run list --workflow hotfix-fastpath.yml --branch main --limit 1
gh run watch <RUN_ID>
# Illustrative: build-sign-push pass 3m15s; gitops-digest-bump pass 20s.

# The approver merges the digest-bump PR after review, in the GitOps
# repository. Argo CD syncs on that merge, through its webhook. Use a
# manual sync only if the webhook was missed. A manual sync does not prune:
# pruning deletes live objects that Git does not list, which can remove a
# live fix that Git has not caught up with.
argocd app wait bookstore-catalog-us-east --health --sync
# Illustrative: Application Healthy and Synced.
```

### 5. Verify recovery

```sh
# Symptom metric (the 5xx rate that paged):
kubectl -n monitoring exec -ti prom-stack-kube-prom-prometheus-0 -- \
  promtool query instant http://localhost:9090 \
  'sum(rate(http_requests_total{service="catalog",code=~"5.."}[5m])) /
   sum(rate(http_requests_total{service="catalog"}[5m]))'
# Expect the rate to fall back toward its pre-incident level.

# Customer-facing smoke test:
curl -s 'https://api.bookstore-platform.example.com/v1/catalog/search?q=kubernetes&pagination_size=100' \
  | jq '.results | length'
# Expected: 100, the page size asked for. The bug returned 0.

# Status-page update + Slack mitigated message.
```

### 6. Cleanup PR (within 24 hours)

```sh
# The cleanup-owner (@bob) opens the follow-up.
git checkout -b cleanup/INC-2026-05-20-001-catalog-tests

# Add the regression test that would have caught the bug.
cat <<'EOF' > internal/search/service_missing_sortkeys_test.go
func TestSearch_MissingSortKeys(t *testing.T) {
    s := NewService(...)
    opts := SearchOptions{} // SortKeys not set
    res, err := s.Search(context.Background(), opts)
    require.NoError(t, err)
    require.NotNil(t, res)
}
EOF

# The regression test is the control. No admission policy can see this
# class of nil-deref in application code.
git push origin cleanup/INC-2026-05-20-001-catalog-tests
gh pr create \
  --title "Cleanup: INC-2026-05-20-001 catalog hotfix - tests + docs" \
  --body "Follows hotfix #4321 in INC-2026-05-20-001.
Includes:
- Regression test for the nil-deref.
- Inline documentation explaining the missing-SortKeys path.

Reviewers: standard flow; no bypass."

# This PR runs the FULL pipeline (no fast-path):
gh pr checks <CLEANUP_PR>
# Illustrative output:
# lint                pass
# unit-tests          pass
# integration-tests   pass    (the slow piece; 15 min)
# e2e-tests           pass    (10 min)
# perf-regression     pass    (5 min)
# trivy-scan          pass
# build-cosign-push   pass

# Standard review (1+ reviewers); merge through the normal flow.
```

### 7. Postmortem (within 48 hours)

```sh
mkdir -p postmortems
cp examples/bookstore-platform/runbooks/postmortem-template.md \
   postmortems/INC-2026-05-20-001.md
$EDITOR postmortems/INC-2026-05-20-001.md

# Hotfix-specific sections (appended to the file):
cat <<EOF >> postmortems/INC-2026-05-20-001.md
## Hotfix-specific sections

**Why was a hotfix needed?**
- The regression manifested on enterprise tenants only (pagination_size > 50).
- Rollback would have lost ~10 minutes of post-deploy normal traffic.
- The fix was a known single-line change; the hotfix lane was faster
  than rollback + re-deploy.

**Could the incident have been a flag flip / rollback?**
- Flag flip: NO; the bad code path was not flag-gated.
- Rollback: YES; it would have worked. The team chose hotfix to avoid
  the post-rollback re-deploy cycle. POSTMORTEM DECISION: in
  retrospect, rollback would have been the right call;
  documented in action items below.

**Was the breakglass role used?** NO.

**Action items:**
- [x] @bob: ship the cleanup PR (merged).
- [ ] @charlie: review whether the integration-test suite COULD have
  caught the bug; if yes, the gap is "test was missing"; if no,
  the gap is "we test integration in a too-narrow way".
- [ ] @platform-team: update the hotfix runbook to make "rollback
  first" explicit when a rollback target exists.
EOF
```

### 8. Exercise the breakglass role (dry-run in dev)

```sh
# In #bookstore-platform-status:
# "DECLARING BREAKGLASS DRY-RUN — DRILL-2026-05-20
#  Approver: @alice
#  Cleanup-owner: @bob
#  Account: dev only"

# Log in to Vault with MFA first. Then assume the role (one-hour session).
# role_session_name is your handle. CloudTrail records it as the session's
# user name, and the 24-hour review below searches on it. Without it, Vault
# generates a name that the review cannot find.
ROLE_CREDS=$(vault read -format=json aws/sts/breakglass-emergency \
  role_session_name=alice | jq -r '.data')
export AWS_ACCESS_KEY_ID=$(echo $ROLE_CREDS | jq -r '.access_key')
export AWS_SECRET_ACCESS_KEY=$(echo $ROLE_CREDS | jq -r '.secret_key')
export AWS_SESSION_TOKEN=$(echo $ROLE_CREDS | jq -r '.security_token')

# Confirm the identity. Illustrative output:
aws sts get-caller-identity
# {
#   "UserId": "AROA...:alice",
#   "Account": "123456789012",
#   "Arn": "arn:aws:sts::123456789012:assumed-role/breakglass-emergency/alice"
# }

# Read-only checks the policy allows, to exercise the role:
aws ec2 describe-vpcs --region us-east-1 | head
aws s3 ls s3://bookstore-platform-assets-dev | head

# The guardrail must hold. This is a deliberate action in the dev account:
# it should fail, and the attempt is itself recorded in CloudTrail.
aws cloudtrail stop-logging --name <TRAIL_NAME>
# Illustrative output:
# An error occurred (AccessDenied) when calling the StopLogging operation:
#   ... with an explicit deny in an identity-based policy

# Clear the credentials from the shell. The session ends at its one-hour
# TTL. Vault cannot revoke a single STS credential, so `vault lease revoke`
# does not end the session. To cut every session the role issued before a
# moment, attach a deny on aws:TokenIssueTime to the role. That affects every
# session of the role, not only yours.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

# Run the cleanup checklist (see
# examples/bookstore-platform/hotfix/cleanup-after-breakglass.md):
# alice is the role_session_name passed to Vault above.
aws cloudtrail lookup-events \
  --lookup-attributes "AttributeKey=UserName,AttributeValue=alice" \
  --start-time "2026-05-20T13:00:00Z" \
  --end-time   "2026-05-20T14:00:00Z" \
  --output table
# LookupEvents returns management events. Data events, such as S3 object
# reads, appear only if the trail records them, so check the trail too.
# Save the output with the postmortem.

# Drift check: the same read-only plan the nightly drift job runs
# (examples/bookstore-platform/terraform/drift-check/nightly-drift.yml).
terraform -chdir=<TERRAFORM_DIR> plan -refresh-only \
  -out=post-breakglass-drift.tfplan
# Inspect for any unexpected changes.
```

### Break-glass inside the cluster: a grant that expires (kind)

**Run it with its script.** The blocks in steps 8a to 8k show what
[labs/15-09-breakglass.sh](../examples/security-lab/labs/15-09-breakglass.sh)
runs, so do not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/15-09-breakglass.sh`.
It needs GNU `date` and makes its own kind cluster.

The AWS role above ends by itself after one hour, and it never touches
Kubernetes. The cluster is a separate system with its own permissions, and it
has its own anti-pattern: **a standing cluster-admin binding**. That is a
ClusterRoleBinding of `cluster-admin` to a person, a group or a ServiceAccount
that stays after the incident. The role gives "super-user access to perform
any action on any resource". In a ClusterRoleBinding that means full control
of every namespace. In a RoleBinding it means full control of that one
namespace, including the namespace itself
([RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)).
Kubernetes says administrators "should not use cluster-admin accounts except
where specifically needed", that members of `system:masters` bypass RBAC and
cannot be revoked by removing bindings, and that RBAC should be reviewed
periodically for redundant entries
([RBAC good
practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)).
This is the "Standing admin" row in
[Threats and controls](#threats-and-controls).

The steps below build the opposite. The identity holds nothing at rest: a
ServiceAccount and a Role, with no binding. A grant is two things that both
end. One is a RoleBinding that someone removes. The other is a credential
that expires, in one of two forms: a ServiceAccount token from
`kubectl create token --duration`, or a client certificate from a
CertificateSigningRequest with `spec.expirationSeconds`. The cluster is a
kind cluster that the script builds for itself, because the API server needs
audit flags when it starts and a cluster made earlier cannot be changed to
write an audit log. Steps 8a to 8k are the recording described in the Lab
tier line at the top of the chapter.

The lab found five things that the steps show and that a reader should know
first:

- Both credentials have a ten-minute floor. The API refuses a token for
  `--duration=1m` (8d), and `expirationSeconds` has a minimum of 600 (8e).
- A certificate asked for 600 seconds ran for 900, because the signer
  backdates the start (8e). It stops working the moment its end passes (8h).
- A token was still accepted 6 seconds after its `exp` and refused at 76
  seconds. The API server allows a minute of leeway (8h). Expiry is not an
  instant, so the binding is the control that acts at once (8g).
- An expired credential leaves no name in the audit log: the entry is a 401
  with no user, and it cannot say whether a token or a certificate expired
  (8i).
- The audit log records who asked for a token, never the token (8f). The
  Kubernetes docs say that issued tokens are not recorded centrally, so one
  token cannot be revoked on its own before it expires ([managing service
  accounts](https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/)).
  That holds for the unbound token the lab uses. Removing the binding, or
  deleting the ServiceAccount, are the levers for it. A token bound to a
  Secret at creation can be revoked alone, by deleting the Secret (cited,
  not run; see "Cited, not run" below).

The commands in 8a to 8k use these shell variables, which the script sets.
`$WORK` is a private temporary directory that holds the manifests, the keys
and the two kubeconfigs, and `$SA_KC` and `$CERT_KC` are the kubeconfigs the
responder uses.

```sh
CLUSTER=p15-09-audit
NS=p15-09-app
CERT_USER=p15-09-alice
CERT_GROUP=p15-09-breakglass
SA_USER="system:serviceaccount:$NS:breakglass"
AUDIT_NODE="$CLUSTER-control-plane"
```

### 8a. The cluster and the target

The script writes a one-node kind cluster, `p15-09-audit`, whose API server
runs with `--audit-policy-file` and `--audit-log-path`. The kind
[auditing page](https://kind.sigs.k8s.io/docs/user/auditing/) shows how the
flags, the mounts and the volumes fit together, and the policy is
[audit-policy.yaml](../examples/security-lab/audit/audit-policy.yaml). The
policy records secrets, ConfigMaps and token requests at the Metadata level,
so no value reaches the log. It records changes to pods and to RBAC objects
with their request body. Everything else is Metadata. The first two checks
confirm the context and the audit flags in the API server's manifest.

```sh
kubectl config current-context
```

<!-- gate: output -->
```text
kind-p15-09-audit
```

```sh
docker exec "$AUDIT_NODE" grep -n 'audit-' \
  /etc/kubernetes/manifests/kube-apiserver.yaml | head -4
```

<!-- gate: output -->
```text
43:    - --audit-policy-file=/etc/kubernetes/policies/audit-policy.yaml
44:    - --audit-log-path=/var/log/kubernetes/kube-apiserver-audit.log
86:      name: audit-logs
88:      name: audit-policies
```

The target is one Deployment, `search`, in a namespace labelled `restricted`
for enforce, audit and warn. It carries the full workload baseline that
[Part 01 ch.01](../01-core-workloads/01-pods.md) explains field by field.
The image is busybox, pinned by digest, with the tag in a comment. The
manifest sets UID and GID 65534 by number, so `runAsNonRoot` can be checked.
The last object is the namespace's default-deny NetworkPolicy, as
[Part 02 ch.06](../02-networking/06-network-policies.md) teaches it. It
selects every pod and names both directions with no rules, so nothing is
allowed in or out. The workload needs no allow, because `search` only prints
a line and sleeps. The lab does not test the policy: it has no second pod to
send traffic. A real workload adds its allows, and DNS egress, beside this
object. Save the manifest as `$WORK/app.yaml`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p15-09-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: search
  namespace: p15-09-app
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: search
  namespace: p15-09-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app: search
  template:
    metadata:
      labels:
        app: search
    spec:
      serviceAccountName: search
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
          command: ["sh", "-c", "echo search up; sleep 86400"]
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
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p15-09-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

```sh
kubectl apply -f "$WORK/app.yaml"
kubectl -n "$NS" rollout status deploy/search --timeout=180s
```

<!-- gate: output -->
```text
namespace/p15-09-app created
serviceaccount/search created
deployment.apps/search created
networkpolicy.networking.k8s.io/default-deny created
Waiting for deployment "search" rollout to finish: 0 of 1 updated replicas are available...
deployment "search" successfully rolled out
```

### 8b. Find the anti-pattern

Before any emergency, list every binding to `cluster-admin`. Each line gives
the binding kind, its name and its subjects. The query matches the role named
`cluster-admin` only: a copy of its rules under another name has the same
power and is not found, so read ClusterRoles with `*` rules too.

```sh
CA_QUERY='.items[] | select(.roleRef.name == "cluster-admin")
  | .kind + " " + .metadata.name + " -> "
  + ([.subjects[]? | .kind + ":" + .name] | join(","))'
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY"
```

<!-- gate: output -->
```text
ClusterRoleBinding cluster-admin -> Group:system:masters
ClusterRoleBinding kubeadm:cluster-admins -> Group:kubeadm:cluster-admins
```

A new kind cluster has two. The first is the default binding to
`system:masters`, which the RBAC page names. The second is to
`kubeadm:cluster-admins`, a group that kubeadm binds to `cluster-admin`
during `kubeadm init` on v1.29 or later.
[Part 05 ch.01](../05-security/01-authn-authz-rbac.md) gives the source, the
kubeadm [implementation
details](https://kubernetes.io/docs/reference/setup-tools/kubeadm/implementation-details/)
page. Both are the cluster's own, and the break-glass grant must leave this
list unchanged. Run
the query before an emergency, after it, and on a schedule. A line that
appears during an incident and is still there afterwards is the anti-pattern
growing back. Members of `system:masters` are not removed by deleting a
binding, so a line for that group is a finding to explain, not to delete.

### 8c. The identity at rest

The break-glass identity is a ServiceAccount and a namespaced Role. The
ServiceAccount mounts no token, so no pod in the namespace receives it by
accident. The Role is a Role, not a ClusterRole,
so a binding to it cannot reach another namespace. It covers what a responder
needs for this app: restart or scale the Deployment, delete a stuck pod, read
logs. It has no `secrets`, no `pods/exec`, no `create` on pods and no RBAC
objects. These objects are not workloads, so the pod baseline does not apply
to them. Save the file as `$WORK/identity.yaml`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: breakglass
  namespace: p15-09-app
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: breakglass-search
  namespace: p15-09-app
rules:
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "patch"]
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    verbs: ["get", "update", "patch"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch", "delete"]
  - apiGroups: [""]
    resources: ["pods/log"]
    verbs: ["get"]
```

```sh
kubectl apply -f "$WORK/identity.yaml"
kubectl -n "$NS" get rolebindings,clusterrolebindings -o name \
  | grep -c breakglass
```

<!-- gate: output -->
```text
serviceaccount/breakglass created
role.rbac.authorization.k8s.io/breakglass-search created
0
```

The last line is the count of bindings that mention the identity: none, so it
holds no authority yet.

"Narrow enough" has a limit. The Role cannot read Secrets, but `patch` on
Deployments lets its holder change what the pods run and mount, so the
namespace's Secrets are within reach by that route. RBAC cannot restrict
`patch` to some fields. The lab did not try it. Keep the break-glass Role to
a namespace that holds nothing the responder should not see, and treat the
use of `patch` as the thing the audit log must show.

### 8d. The grant, with a token

Start with a request that the API server refuses. A token lifetime under ten
minutes is rejected. The `kubectl create token` reference says only that
`--duration` is the requested lifetime and that the server may return a
different one
([reference](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_create/kubectl_create_token/)).
The floor is in the TokenRequest validation code, `MinTokenAgeSec = 10 * 60`
([validation.go](https://raw.githubusercontent.com/kubernetes/kubernetes/master/pkg/apis/authentication/validation/validation.go)).
This is a deliberate action: the request is meant to fail.

```sh
kubectl -n "$NS" create token breakglass --duration=1m
```

<!-- gate: output -->
```text
error: failed to create token: TokenRequest.authentication.k8s.io "" is invalid: spec.expirationSeconds: Invalid value: 60: may not specify a duration less than 10 minutes
```

The grant is a RoleBinding and a token. The binding carries three
annotations: the incident, the approver and the time the grant ends. They are
a record that shows in the audit log (8f) and that the sweep reads (8j).
They enforce nothing by themselves. Save the file as
`$WORK/binding-sa.yaml`, and put a time ten minutes ahead, in RFC 3339 UTC,
where the placeholder is. The lab computes it with
`date -u -d '+10 minutes' +%Y-%m-%dT%H:%M:%SZ`.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: breakglass-sa
  namespace: p15-09-app
  labels:
    app.kubernetes.io/part-of: breakglass
  annotations:
    breakglass.example.invalid/incident: DRILL-001
    breakglass.example.invalid/approver: alice
    breakglass.example.invalid/expires: "<RFC 3339 UTC time, 10 minutes ahead>"
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: breakglass-search
subjects:
  - kind: ServiceAccount
    name: breakglass
    namespace: p15-09-app
```

The commands apply the binding, request the token and put it in a kubeconfig
that holds only the cluster address, its CA and this credential, never the
admin certificate. The `--token` argument puts the token in the argument list
of that one command, where another user of the same host can read it with
`ps`. The lab runs on a single-user runner. On a shared host use the
certificate form in 8e, whose arguments are file paths.

```sh
kubectl apply -f "$WORK/binding-sa.yaml"
TOKEN=$(kubectl -n "$NS" create token breakglass --duration=10m)
kubectl config set-credentials breakglass --token="$TOKEN" \
  --kubeconfig "$SA_KC" >/dev/null
kubectl config set-context breakglass --cluster="$CLUSTER" \
  --user=breakglass --namespace="$NS" --kubeconfig "$SA_KC" >/dev/null
kubectl config use-context breakglass --kubeconfig "$SA_KC"
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io/breakglass-sa created
Switched to context "breakglass".
```

The server may issue a different lifetime from the one asked for, so the lab
reads the claims back. A service account token is a JWT. `jwt_claims` is a
small shell function that decodes the middle part of `$TOKEN` and prints the
claims, without printing the token. The script keeps the `exp` claim in
`SA_EXP` for 8h.

```sh
jwt_claims() {
  local p; p=$(printf '%s' "$TOKEN" | cut -d. -f2 | tr '_-' '/+')
  while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
  printf '%s' "$p" | base64 -d 2>/dev/null
}
SA_EXP=$(jwt_claims | jq -r .exp)
jwt_claims | jq '{sub, lifetime_seconds: (.exp - .iat)}'
```

<!-- gate: output -->
```text
{
  "sub": "system:serviceaccount:p15-09-app:breakglass",
  "lifetime_seconds": 600
}
```

What the token holds in the namespace is the four lines below. The filter
drops the discovery rules every authenticated caller has and keeps the
Role's.

```sh
kubectl --kubeconfig "$SA_KC" auth can-i --list -n "$NS" \
  | grep -v -E 'selfsubject|clustertrustbundles|^Resources|^ *\[' \
  | sed 's/  */ /g'
```

<!-- gate: output -->
```text
pods [] [] [get list watch delete]
deployments.apps [] [] [get list watch patch]
deployments.apps/scale [] [] [get update patch]
pods/log [] [] [get]
```

The responder's work runs under the token: look at the pods, scale up,
restart, wait for the rollout, read a log line. The pod names and the `AGE`
column differ between runs.

```sh
kubectl --kubeconfig "$SA_KC" get pods
kubectl --kubeconfig "$SA_KC" scale deploy/search --replicas=2
kubectl --kubeconfig "$SA_KC" rollout restart deploy/search
kubectl --kubeconfig "$SA_KC" rollout status deploy/search --timeout=180s
kubectl --kubeconfig "$SA_KC" logs deploy/search --tail=1
```

<!-- gate: output -->
```text
NAME                      READY   STATUS    RESTARTS   AGE
search-6c79f47468-85fll   1/1     Running   0          2s
deployment.apps/search scaled
deployment.apps/search restarted
Waiting for deployment "search" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "search" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "search" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "search" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "search" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "search" rollout to finish: 1 old replicas are pending termination...
deployment "search" successfully rolled out
Found 4 pods, using pod/search-6c79f47468-85fll
search up
```

Each attempt below is a deliberate action, and each must fail: read Secrets,
exec into a pod, and list pods in `kube-system`.

```sh
kubectl --kubeconfig "$SA_KC" get secrets
kubectl --kubeconfig "$SA_KC" exec deploy/search -- id
kubectl --kubeconfig "$SA_KC" -n kube-system get pods
```

<!-- gate: output -->
```text
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:p15-09-app:breakglass" cannot list resource "secrets" in API group "" in the namespace "p15-09-app"
error: unable to upgrade connection: pods "search-75cdb448bc-7k54n" is forbidden: User "system:serviceaccount:p15-09-app:breakglass" cannot create resource "pods/exec" in API group "" in the namespace "p15-09-app"
Error from server (Forbidden): pods is forbidden: User "system:serviceaccount:p15-09-app:breakglass" cannot list resource "pods" in API group "" in the namespace "kube-system"
```

The last deliberate action tries to bind the token's identity to
`cluster-admin`, which is what an attacker with this token would try next.
It fails because creating a binding needs every permission in the referenced
role at that scope, or the `bind` verb on the role, and the Role grants
neither ([RBAC, privilege escalation
prevention](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)).

```sh
kubectl --kubeconfig "$SA_KC" create clusterrolebinding bg-escalate \
  --clusterrole=cluster-admin --serviceaccount="$NS:breakglass"
```

<!-- gate: output -->
```text
error: failed to create clusterrolebinding: clusterrolebindings.rbac.authorization.k8s.io is forbidden: User "system:serviceaccount:p15-09-app:breakglass" cannot create resource "clusterrolebindings" in API group "rbac.authorization.k8s.io" at the cluster scope
```

The script also asserts what it just showed, and prints one line for each
assertion that holds:

<!-- gate: output -->
```text
check ok: the token can patch deployments in the namespace
check ok: the token cannot read secrets
check ok: the token cannot create bindings
```

### 8e. The certificate form

The second form is a client certificate. The holder gets it from a
CertificateSigningRequest, signed by the cluster's client signer. The
certificate's subject carries the identity: `CN` is the user name and `O` is
the group ([issue a certificate for an X.509
client](https://kubernetes.io/docs/tasks/tls/certificate-issue-client-csr/)).
No object exists for the user. The binding names the group, so any holder of
a certificate with that `O` value is covered.

```sh
openssl genrsa -out "$WORK/$CERT_USER.key" 3072 2>/dev/null
openssl req -new -key "$WORK/$CERT_USER.key" -out "$WORK/$CERT_USER.csr" \
  -subj "/CN=$CERT_USER/O=$CERT_GROUP"
openssl req -in "$WORK/$CERT_USER.csr" -noout -subject
```

<!-- gate: output -->
```text
subject=CN=p15-09-alice, O=p15-09-breakglass
```

The request names the signer `kubernetes.io/kube-apiserver-client`, which
signs client certificates the API server honours, asks for
`expirationSeconds: 600`, and lists the usage `client auth`. The minimum for
`expirationSeconds` is 600, and the controller manager never approves this
signer's requests by itself
([CSR reference](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)).
The CSR is cluster-scoped. Its `request` field holds the base64 of the
`.csr` file on one line, which only the shell can fill in, so `jq` builds the
object and writes it as JSON, which `kubectl apply` reads like YAML.

```sh
CSR_B64=$(base64 < "$WORK/$CERT_USER.csr" | tr -d '\n')
jq -n --arg name "$CERT_USER" --arg req "$CSR_B64" '{
  apiVersion: "certificates.k8s.io/v1",
  kind: "CertificateSigningRequest",
  metadata: {name: $name},
  spec: {
    request: $req,
    signerName: "kubernetes.io/kube-apiserver-client",
    expirationSeconds: 600,
    usages: ["client auth"]
  }
}' > "$WORK/csr.json"
```

```sh
kubectl apply -f "$WORK/csr.json"
kubectl get csr "$CERT_USER" \
  -o jsonpath='{.spec.signerName} {.spec.expirationSeconds}{"\n"}'
kubectl certificate approve "$CERT_USER"
```

<!-- gate: output -->
```text
certificatesigningrequest.certificates.k8s.io/p15-09-alice created
kubernetes.io/kube-apiserver-client 600
certificatesigningrequest.certificates.k8s.io/p15-09-alice approved
```

The approval is the human decision. In the lab the same account applies and
approves the request; in a real drill the approver is a second person, and
the approval shows in the audit log (8f). After approval the signer fills in
the certificate, which the script saves to `$WORK/p15-09-alice.crt`.

```sh
kubectl get csr "$CERT_USER" --no-headers | awk '{print $1, $(NF-1), $NF}'
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -subject -issuer
```

<!-- gate: output -->
```text
p15-09-alice 10m Approved,Issued
subject=O=p15-09-breakglass, CN=p15-09-alice
issuer=CN=kubernetes
```

The script reads the certificate's `notBefore` and `notAfter` into
`CERT_START` and `CERT_END`, in seconds (this uses GNU `date`; see the Lab
tier line).

```sh
CERT_START=$(date -d "$(openssl x509 -in "$WORK/$CERT_USER.crt" -noout \
  -startdate | cut -d= -f2)" +%s)
CERT_END=$(date -d "$(openssl x509 -in "$WORK/$CERT_USER.crt" -noout \
  -enddate | cut -d= -f2)" +%s)
echo "certificate lifetime: $((CERT_END - CERT_START)) seconds"
```

<!-- gate: output -->
```text
certificate lifetime: 900 seconds
```

The request said 600 and the certificate spans 900. The signer backdates
`notBefore` by five minutes. The Kubernetes source says so: the built-in
signer passes `Backdate: 5 * time.Minute` and `Short: 8 * time.Hour`
([signer.go](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/certificates/signer/signer.go)),
and for a certificate shorter than `Short` the policy sets `NotBefore = Now()
- Backdate` and `NotAfter = Now() + TTL`
([policies.go](https://github.com/kubernetes/kubernetes/blob/v1.37.0/pkg/controller/certificates/authority/policies.go)).
So the span is the request plus five minutes, and the certificate ends ten
minutes after it was issued. The recording shows the 900-second span and the
refusal just after the end (8h). The same file explains the ten-minute
floor: its comment calls ten minutes "2x hard coded backdate". The usable
time is the request, not the span. Measure both on your own cluster before
you plan a drill around them.

Next the kubeconfig. It embeds the certificate and the key, and its command
line holds only paths. Before any binding exists, the certificate
authenticates and has no authority, so the answer is a 403 with the user's
name, not a 401.

```sh
kubectl config set-credentials "$CERT_USER" \
  --client-certificate="$WORK/$CERT_USER.crt" \
  --client-key="$WORK/$CERT_USER.key" --embed-certs=true \
  --kubeconfig "$CERT_KC" >/dev/null
kubectl config set-context breakglass --cluster="$CLUSTER" \
  --user="$CERT_USER" --namespace="$NS" --kubeconfig "$CERT_KC" >/dev/null
kubectl config use-context breakglass --kubeconfig "$CERT_KC" >/dev/null
kubectl --kubeconfig "$CERT_KC" get pods
```

<!-- gate: output -->
```text
Error from server (Forbidden): pods is forbidden: User "p15-09-alice" cannot list resource "pods" in API group "" in the namespace "p15-09-app"
```

The group binding is the grant. It is the same RoleBinding as before with a
Group subject, so `O` decides who it covers. Save the file as
`$WORK/binding-group.yaml`, with the same expiry placeholder as in 8d.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: breakglass-group
  namespace: p15-09-app
  labels:
    app.kubernetes.io/part-of: breakglass
  annotations:
    breakglass.example.invalid/incident: DRILL-001
    breakglass.example.invalid/approver: alice
    breakglass.example.invalid/expires: "<RFC 3339 UTC time, 10 minutes ahead>"
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: breakglass-search
subjects:
  - kind: Group
    name: p15-09-breakglass
    apiGroup: rbac.authorization.k8s.io
```

With the binding in place the same certificate lists pods and scales the
Deployment, and the attempt to read Secrets is refused (a deliberate
action). The pod names and ages differ between runs.

```sh
kubectl apply -f "$WORK/binding-group.yaml"
kubectl --kubeconfig "$CERT_KC" get pods
kubectl --kubeconfig "$CERT_KC" scale deploy/search --replicas=1
kubectl --kubeconfig "$CERT_KC" get secrets
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io/breakglass-group created
NAME                      READY   STATUS        RESTARTS   AGE
search-6c79f47468-85fll   1/1     Terminating   0          5s
search-6c79f47468-xjk8p   1/1     Terminating   0          3s
search-75cdb448bc-7k54n   1/1     Running       0          2s
search-75cdb448bc-8jhmn   1/1     Running       0          2s
deployment.apps/search scaled
Error from server (Forbidden): secrets is forbidden: User "p15-09-alice" cannot list resource "secrets" in API group "" in the namespace "p15-09-app"
```

<!-- gate: output -->
```text
check ok: the certificate holder can patch deployments through the group
```

Pick the form by who must be named. A token belongs to a ServiceAccount, so
every responder who uses it appears in the audit log as the same
`system:serviceaccount:` user (8f). Use it from a script or a bastion that
should hold one shared identity. A certificate carries a person in `CN`, so
the log names the person. Use it when the audit trail must say who acted.

### 8f. Where the use shows up

The use shows up in the API server's audit log, which the kind lab reads from
the node. Each entry has the user and the user's groups, the verb, the
resource and name, the response code, and annotations that the authorization
step adds, among them the decision and the reason
([Auditing](https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/) and
the [audit event
fields](https://kubernetes.io/docs/reference/config-api/apiserver-audit.v1/)).
The script copies the log out of the node with the command below, and the
`jq` filters read the copy.

```sh
docker exec "$AUDIT_NODE" cat /var/log/kubernetes/kube-apiserver-audit.log \
  > "$WORK/audit.log"
```

The first query lists the two identities with their groups. The
ServiceAccount carries its namespace's group. The certificate user carries
the group from the certificate's `O`.

```sh
jq -r 'select(.user.username == "system:serviceaccount:p15-09-app:breakglass"
  or .user.username == "p15-09-alice")
  | .user.username + " | " + (.user.groups | join(","))' \
  "$WORK/audit.log" | sort -u
```

<!-- gate: output -->
```text
p15-09-alice | p15-09-breakglass,system:authenticated
system:serviceaccount:p15-09-app:breakglass | system:serviceaccounts,system:serviceaccounts:p15-09-app,system:authenticated
```

Next, every event for each identity, in order, as verb, resource, name, code
and decision. `EV` is the filter that prints that line:

```sh
EV='select(.objectRef != null) | [.verb,
  ((.objectRef.resource // "-")
   + (if .objectRef.subresource then "/" + .objectRef.subresource else "" end)),
  (.objectRef.name // "-"), (.responseStatus.code | tostring),
  (.annotations["authorization.k8s.io/decision"] // "-")] | join(" ")'
jq -r "select(.user.username == \"$SA_USER\") | $EV" "$WORK/audit.log" | uniq
```

<!-- gate: output -->
```text
create selfsubjectrulesreviews - 201 allow
list pods - 200 allow
get deployments search 200 allow
patch deployments/scale search 200 allow
get deployments search 200 allow
patch deployments search 200 allow
get deployments search 200 allow
watch deployments search 200 allow
get deployments search 200 allow
list pods - 200 allow
get pods/log search-6c79f47468-85fll 200 allow
list secrets - 403 forbid
get deployments search 200 allow
list pods - 200 allow
get pods/exec search-75cdb448bc-7k54n 403 forbid
create pods/exec search-75cdb448bc-7k54n 403 forbid
list pods - 403 forbid
create clusterrolebindings - 403 forbid
create selfsubjectaccessreviews - 201 allow
```

Every step of 8d is there, and so are the refusals: `forbid` for the Secrets
read, the exec and the binding attempt. The same for the certificate user:

```sh
jq -r "select(.user.username == \"$CERT_USER\") | $EV" "$WORK/audit.log" | uniq
```

<!-- gate: output -->
```text
list pods - 403 forbid
list pods - 200 allow
get deployments search 200 allow
patch deployments/scale search 200 allow
list secrets - 403 forbid
create selfsubjectaccessreviews - 201 allow
```

The `authorization.k8s.io/reason` annotation names the binding that allowed a
call, so the log says which grant was used:

```sh
jq -r 'select(.user.username == "system:serviceaccount:p15-09-app:breakglass"
  and .responseStatus.code == 200 and .verb == "patch")
  | .annotations["authorization.k8s.io/reason"]' "$WORK/audit.log" | sort -u
```

<!-- gate: output -->
```text
RBAC: allowed by RoleBinding "breakglass-sa/p15-09-app" of Role "breakglass-search" to ServiceAccount "breakglass/p15-09-app"
```

The grant itself is in the log. The policy records RBAC changes with their
request body, so the expiry annotation is in the entry for each binding
create. The creator is `kubernetes-admin`, the cluster admin account the
script used. The `sed` replaces the time with a placeholder because it
varies between runs.

```sh
jq -r 'select(.objectRef.namespace == "p15-09-app"
  and .objectRef.resource == "rolebindings" and .verb == "create")
  | .user.username + " created " + .objectRef.name + ", expires "
  + .requestObject.metadata.annotations["breakglass.example.invalid/expires"]' \
  "$WORK/audit.log" | sed -E 's/expires [0-9TZ:-]+$/expires <time>/'
```

<!-- gate: output -->
```text
kubernetes-admin created breakglass-sa, expires <time>
kubernetes-admin created breakglass-group, expires <time>
```

The two token requests are in the log too. The one-minute request got 422
and the ten-minute request got 201. Token requests are recorded at the
Metadata level, so the entry shows who asked and the result, and has no
request body.

```sh
jq -r 'select(.objectRef.resource == "serviceaccounts"
  and .objectRef.subresource == "token" and .verb == "create"
  and .objectRef.name == "breakglass")
  | .user.username + " requested a token for " + .objectRef.name
  + ", code " + (.responseStatus.code | tostring)
  + ", has a request body: " + (.requestObject != null | tostring)' \
  "$WORK/audit.log"
```

<!-- gate: output -->
```text
kubernetes-admin requested a token for breakglass, code 422, has a request body: false
kubernetes-admin requested a token for breakglass, code 201, has a request body: false
```

The certificate's path through the cluster is in the CSR events: the create,
the approval by the approver, and the controller's `update .../status` that
issues the certificate.

```sh
jq -r 'select(.objectRef.name == "p15-09-alice"
  and .objectRef.resource == "certificatesigningrequests")
  | .user.username + " " + .verb + " " + .objectRef.name
  + (if .objectRef.subresource then "/" + .objectRef.subresource else "" end)' \
  "$WORK/audit.log" | uniq
```

<!-- gate: output -->
```text
kubernetes-admin get p15-09-alice
kubernetes-admin create p15-09-alice
kubernetes-admin get p15-09-alice
kubernetes-admin update p15-09-alice/approval
system:serviceaccount:kube-system:certificate-controller update p15-09-alice/status
kubernetes-admin get p15-09-alice
```

Last, the token's value is searched for in the log. It must not be there.

```sh
echo "the token appears in the audit log $(grep -cF "$TOKEN" "$WORK/audit.log") times"
```

<!-- gate: output -->
```text
the token appears in the audit log 0 times
```

<!-- gate: output -->
```text
check ok: the audit log names the break-glass ServiceAccount
check ok: the audit log names the certificate user
check ok: the audit log holds no copy of the token
```

The gap is the alert. The kind lab reads the log by hand after the fact,
which is what the AWS side does with CloudTrail in step 8. A real cluster
should ship the same events to a log system and alert on the first request by
the break-glass identity. [Part 05
ch.08](../05-security/08-audit-detection-and-incident-response.md) builds the
detection side, and [Part 14
ch.13](../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md)
covers runtime defense on EKS. On EKS the audit log does not exist until you
turn it on: the control plane's `audit` log type is off by default, and it
goes to CloudWatch Logs once enabled ([EKS control plane
logs](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html)).
This guide ships no alert rule, and the lab does not run on EKS.

### 8g. Remove a binding while the credential lives

Deleting a binding removes what it allows, at once, even when the credential
is still valid. Here the group binding goes while the certificate has not
reached its end. `openssl x509 -checkend 0` asks whether the certificate has
expired now, and the answer is that it will not expire. The API server still
refuses the certificate, because its group now grants nothing. The token has
its own binding, which is intact, so it still works.

```sh
kubectl -n "$NS" delete rolebinding breakglass-group
kubectl --kubeconfig "$CERT_KC" get pods
kubectl --kubeconfig "$CERT_KC" auth can-i patch deployments
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -checkend 0
kubectl --kubeconfig "$SA_KC" get pods
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io "breakglass-group" deleted from p15-09-app namespace
Error from server (Forbidden): pods is forbidden: User "p15-09-alice" cannot list resource "pods" in API group "" in the namespace "p15-09-app"
no
Certificate will not expire
NAME                      READY   STATUS        RESTARTS   AGE
search-6c79f47468-85fll   1/1     Terminating   0          6s
search-6c79f47468-xjk8p   1/1     Terminating   0          4s
search-75cdb448bc-7k54n   1/1     Running       0          3s
search-75cdb448bc-8jhmn   1/1     Terminating   0          3s
```

<!-- gate: output -->
```text
check ok: with its binding gone the live certificate is refused
check ok: the token, whose binding is intact, still works
```

Authority ends with the binding, on the next request. The credential's
expiry is the backstop, not the control. For a certificate, removing the
binding is the only way to stop it before its end. For a token, the docs say
there is no way to revoke individual tokens, and that deleting and
re-creating the ServiceAccount invalidates every token made for it. That
sentence is about tokens with no bound object, which is the kind the lab
makes. The same page lists a Secret as a bound object that "can be used to
allow revoking a token by deleting the Secret", and `kubectl create token`
takes `--bound-object-kind Secret --bound-object-name NAME` for it. The lab
did not probe a token after its binding was removed, did not delete the
ServiceAccount and did not bind a token to a Secret, so all three are
cited, not run.

### 8h. Expiry, proved

The script waits for both credentials to pass their end with their bindings
still in place, then probes each one. The first run of this lab failed here:
the token was still accepted shortly after its `exp`. The API server
validates the token's time claims with a library whose default leeway is one
minute, and it rejects an expiry only when the time minus the leeway is past
it ([claims.go](https://raw.githubusercontent.com/kubernetes/kubernetes/master/pkg/serviceaccount/claims.go),
[go-jose](https://raw.githubusercontent.com/go-jose/go-jose/main/jwt/validation.go)).
So the script now probes twice: just after the end, and when the token is 75
seconds past its `exp`. The group binding went in 8g, so one binding
remains:

```sh
kubectl -n "$NS" get rolebindings \
  -l app.kubernetes.io/part-of=breakglass -o name
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io/breakglass-sa
```

First probe, a few seconds after both ends. This is a deliberate action: both
credentials are used after they expired. The "seconds ago" values vary
between runs.

```sh
echo "the certificate expired $(( $(date +%s) - CERT_END )) seconds ago, the token's exp passed $(( $(date +%s) - SA_EXP )) seconds ago"
kubectl --kubeconfig "$CERT_KC" get pods
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -checkend 0
kubectl --kubeconfig "$SA_KC" auth can-i patch deployments
```

<!-- gate: output -->
```text
the certificate expired 3 seconds ago, the token's exp passed 6 seconds ago
error: You must be logged in to the server (Unauthorized)
Certificate will expire
yes
```

The certificate is refused 3 seconds after its end, though nothing was
removed. The token, 6 seconds past its `exp`, still answers `yes`.

<!-- gate: output -->
```text
check ok: the expired certificate is refused although its binding existed
```

The second probe waits until the token is 76 seconds past its `exp`:

```sh
echo "the token's exp passed $(( $(date +%s) - SA_EXP )) seconds ago"
kubectl --kubeconfig "$SA_KC" get pods
kubectl --kubeconfig "$SA_KC" auth can-i patch deployments
kubectl -n "$NS" get rolebindings \
  -l app.kubernetes.io/part-of=breakglass -o name
```

<!-- gate: output -->
```text
the token's exp passed 76 seconds ago
error: You must be logged in to the server (Unauthorized)
error: You must be logged in to the server (Unauthorized)
rolebinding.rbac.authorization.k8s.io/breakglass-sa
```

<!-- gate: output -->
```text
check ok: the expired token is refused although its binding exists
```

Both credentials are dead and the binding is still listed. Expiry ends the
credential and leaves the binding, which attaches to the ServiceAccount's
name. RBAC matches subjects by kind, name and namespace, so the next token
minted for that name by anyone who may create tokens is live authority again,
until the binding is gone. The lab did not mint a second token to show it.
The sweep in 8j removes the binding.

Two consequences follow. Size the lifetime for the work, ten minutes for a
quick fix or an hour for a long one, and never "just in case". And do not
treat `exp` as an instant: a token works for up to a minute past it.

### 8i. What the log holds for failures

A request whose credential fails is rejected before it has a user, so its
audit entry has no user name. The 401s below show `user=(none)`. A request
that authenticates and then fails authorization carries the user's name, so
the 403s say who tried. Every entry here came from `kubectl/v1.37.2`.

```sh
jq -r 'select(.responseStatus.code == 401)
  | "401 " + .verb + " " + (.requestURI | split("?")[0])
  + " user=" + (.user.username // "(none)")
  + " agent=" + (.userAgent | split(" ")[0])' "$WORK/audit.log" \
  | sort | uniq -c
```

<!-- gate: output -->
```text
      1 401 create /apis/authorization.k8s.io/v1/selfsubjectaccessreviews user=(none) agent=kubectl/v1.37.2
      1 401 get /apis/apps/v1 user=(none) agent=kubectl/v1.37.2
      4 401 list /api/v1/namespaces/p15-09-app/pods user=(none) agent=kubectl/v1.37.2
```

These six entries are the probes of 8h. Nothing in them says whether a token
or a certificate had expired, or whose it was. The 403s, in contrast, name
the user and the verb:

```sh
jq -r 'select(.responseStatus.code == 403
  and (.user.username == "p15-09-alice"
  or .user.username == "system:serviceaccount:p15-09-app:breakglass"))
  | .user.username + " " + .verb + " " + (.requestURI | split("?")[0])
  + " " + .annotations["authorization.k8s.io/decision"]' "$WORK/audit.log" \
  | sort | uniq -c
```

<!-- gate: output -->
```text
      2 p15-09-alice list /api/v1/namespaces/p15-09-app/pods forbid
      1 p15-09-alice list /api/v1/namespaces/p15-09-app/secrets forbid
      2 system:serviceaccount:p15-09-app:breakglass create /api/v1/namespaces/p15-09-app/pods/search-75cdb448bc-7k54n/exec forbid
      1 system:serviceaccount:p15-09-app:breakglass create /apis/rbac.authorization.k8s.io/v1/clusterrolebindings forbid
      2 system:serviceaccount:p15-09-app:breakglass get /api/v1/namespaces/p15-09-app/pods/search-75cdb448bc-7k54n/exec forbid
      1 system:serviceaccount:p15-09-app:breakglass list /api/v1/namespaces/kube-system/pods forbid
      1 system:serviceaccount:p15-09-app:breakglass list /api/v1/namespaces/p15-09-app/secrets forbid
```

So misuse inside the Role shows by name, and misuse after expiry shows as
401s from an unnamed client. An alert on the break-glass name never fires for
the second case. Alert on bursts of 401s instead, keyed on the fields the
entry does keep, the user agent and the source address. The audit event has
a `sourceIPs` field, which the lab did not print.

### 8j. The sweep, and the query again

The sweep deletes each break-glass RoleBinding whose expiry annotation has
passed. It selects only objects with the label
`app.kubernetes.io/part-of=breakglass`, so it cannot touch anything else.
Run it by hand in the 24-hour cleanup, or from a scheduled job whose own
Role may only list and delete RoleBindings; the lab runs it by hand and
does not build a controller. The loop deletes in `$NS`, which is enough for
one namespace. For more, print each binding's namespace as well.

```sh
export EXPIRES_KEY=breakglass.example.invalid/expires
SWEEP='.items[]
  | select((.metadata.annotations[env.EXPIRES_KEY] // empty | fromdate) < now)
  | .metadata.name'
for b in $(kubectl get rolebindings -A -l app.kubernetes.io/part-of=breakglass \
    -o json | jq -r "$SWEEP"); do
  kubectl -n "$NS" delete rolebinding "$b"
done
```

<!-- gate: output -->
```text
rolebinding.rbac.authorization.k8s.io "breakglass-sa" deleted from p15-09-app namespace
```

```sh
kubectl -n "$NS" get rolebindings -o name | wc -l
```

<!-- gate: output -->
```text
0
```

The CSR is next. The cluster's garbage collector deletes an approved request
an hour after its last state change, and every request once its certificate
has expired ([CSR
reference](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)),
so removing it earlier is tidiness, not a control.

```sh
kubectl delete csr "$CERT_USER"
```

<!-- gate: output -->
```text
certificatesigningrequest.certificates.k8s.io "p15-09-alice" deleted
```

Last, the query from 8b again. The list must equal the one from before the
emergency.

```sh
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY"
```

<!-- gate: output -->
```text
ClusterRoleBinding cluster-admin -> Group:system:masters
ClusterRoleBinding kubeadm:cluster-admins -> Group:kubeadm:cluster-admins
```

<!-- gate: output -->
```text
check ok: no break-glass binding is left
check ok: the cluster-admin bindings are the ones the cluster started with
```

The cleanup checklist in the repository,
`examples/bookstore-platform/hotfix/cleanup-after-breakglass.md`, covers the
AWS side. This extension does not change it. Adding the sweep and the 8b query
to it is a follow-up.

### 8k. Teardown

The lab deletes its namespace and then the kind cluster.

```sh
kubectl delete ns "$NS" --wait=true
```

<!-- gate: output -->
```text
namespace "p15-09-app" deleted
```

```sh
kubectl get ns --no-headers | grep -c '^p15-09-'
```

<!-- gate: output -->
```text
0
```

```sh
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```text
Deleting cluster "p15-09-audit" ...
Deleted nodes: ["p15-09-audit-control-plane"]
```

The script exited 0 with 13 checks passed and 0 failed.

### Cited, not run (steps 8a to 8k)

The lab did not run the items below. Each names the source the chapter relies
on.

- **Revoking a token by deleting the ServiceAccount.** The docs say that
  re-creating the ServiceAccount changes its UID and invalidates its tokens,
  and that there is no central record of issued tokens. See [managing service
  accounts](https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/).
- **Revoking one token by binding it to a Secret.** The same page lists a
  Secret as an object a token can be bound to, "can be used to allow
  revoking a token by deleting the Secret". The command is `kubectl create
  token breakglass --bound-object-kind Secret --bound-object-name NAME`,
  and its help text says the token expires when the object is deleted. The
  lab's token had no bound object, so it was not tried. Whether this is
  worth the extra object for a ten-minute token is a choice for your runbook.
- **A token refused after its binding is removed.** 8g shows this for the
  certificate only. The binding mechanism is the same ([RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)).
- **A second token minted for the ServiceAccount after expiry.** It follows
  from how a binding names its subject, and was not tried.
- **Reading Secrets by patching a Deployment.** Reasoned from the Role in 8c,
  not tried.
- **Members of `system:masters`.** They bypass RBAC and cannot be revoked by
  removing bindings. See [RBAC good
  practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/).
  The lab did not create one.
- **The audit log on EKS.** The lab ran on kind only. The `audit` log type is
  off by default and is enabled per cluster. See [EKS control plane
  logs](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html).
- **A scheduled sweep and an alert on first use.** The lab ran the sweep by
  hand and wrote no alert.
- **Whether the signer backdates `notBefore` in every Kubernetes version.**
  The rule and the five-minute value are in the v1.37.0 source (signer.go
  and policies.go, linked in 8e). The docs do not state them, and other
  versions were not checked. 900 seconds is what the lab measured on
  v1.37.0.

## How it works under the hood

**The fast-path workflow.** It is a separate file with only the fast
steps, so the normal workflow's steps stay as they are. It runs in two
places, and the split is deliberate. On the pull request, the checks job
runs lint, the changed-package unit tests and the scan, with a read-only
token and no OIDC token: nothing from an unmerged branch is built, signed
or pushed. After the approver merges, the same file runs on `push` to
`main` for the merge commit. That run builds, signs and pushes the image,
then opens the digest-bump PR in the GitOps repository.

```yaml
# .github/workflows/hotfix-fastpath.yml (sketch)
name: Hotfix Fast-Path
on:
  pull_request:
    types: [labeled]
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  checks:
    if: github.event_name == 'pull_request' && github.event.label.name == 'hotfix'
    runs-on: ubuntu-22.04
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: ./scripts/ci-lint.sh
      - run: ./scripts/ci-unit-changed.sh        # only the touched package
      - run: ./scripts/ci-scan.sh                # Trivy; non-negotiable
  build-sign-push:
    # Only the merge of a hotfix PR. The squash-merge title starts with
    # "HOTFIX:", and that title is the guard. Branch protection keeps other
    # commits off main.
    if: github.event_name == 'push' && startsWith(github.event.head_commit.message, 'HOTFIX:')
    runs-on: ubuntu-22.04
    permissions:                # a job-level block replaces the workflow's
      contents: read
      id-token: write           # OIDC for cosign keyless and the ECR push role
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: ./scripts/ci-build-cosign-push.sh   # signed image to ECR
  gitops-digest-bump:
    needs: build-sign-push
    runs-on: ubuntu-22.04
    steps:
      - run: ./scripts/ci-gitops-digest-pr.sh    # a PR to the GitOps repo, not a push
```

The push runs on `main`, so its OIDC subject is the one the ECR push role
already trusts. The lane adds no trust. A pull request token has a different
subject, and the role does not accept it, so a build from an unmerged branch
cannot push.

The normal workflow also runs on the push to `main`. It must skip the same
commit, using the same title guard, or the commit builds twice and two digests
can reach the GitOps repository. Add that guard to the normal workflow when you
adopt the lane. This chapter does not change the normal workflow.

The fast-path is a separate file on purpose. Keyless signing binds each
signature to the workflow that made it. This lane signs as
`hotfix-fastpath.yml` on `refs/heads/main`, so its signature subject is
`hotfix-fastpath.yml@refs/heads/main`, which differs from the normal
pipeline's subject. The verify policy must list that subject, or an
enforcing cluster rejects the lane's image. The example policy in
[Part 15 ch.03](03-image-signing-and-provenance.md) lists only the normal
pipeline's subject. Adding this one is a decision you make when you adopt the
lane: review the workflow file as you would review the pipeline, then add the
subject with a comment that names the lane.

**Branch-protection bypass mechanics.** `gh pr merge --admin` asks GitHub
to merge with administrator privileges; the CLI manual describes it as
merging a pull request that does not meet requirements. The enforced control
is the repository's branch-protection setting "Do not allow bypassing the
above settings" (or a ruleset with the same effect). With it on, admins are
subject to the rules, and only the actors on the bypass list can merge past
them. The Bookstore Platform repo lists `@platform-admins` there. The
protected-branches page documents the enforcement option. It does not name
the bypass-list setting, so confirm that setting's name in your repository's
settings before you rely on it. GitHub's organization audit log has a
protected-branch category. Check that it records admin merges before you rely
on it. The post to `#bookstore-platform-audit` is the platform's convention,
and this guide does not ship the bot that sends it.

**The breakglass role's Vault wiring.** Vault's AWS secrets engine
generates **STS credentials** on-demand against a configured IAM
role. The platform's config is below. It is reference; this guide does
not ship it:

```text
vault path        aws/config/root         (IAM user Vault calls sts:AssumeRole with)
vault path        aws/roles/breakglass-emergency
                  ├─ credential_type: assumed_role
                  ├─ role_arns: ["arn:aws:iam::...:role/breakglass-emergency"]
                  ├─ default_sts_ttl: 3600 (one hour)
                  └─ max_sts_ttl: 3600 (IAM's role setting is the hard cap)
```

A user assumes the role via:

```text
vault read aws/sts/breakglass-emergency role_session_name=<HANDLE>
# Returns: access_key, secret_key, security_token, lease_id, lease_duration: 3600
# The session name is the handle the 24-hour review searches on.
```

The MFA gate sits at the Vault login: the user authenticates through an
identity provider that enforces MFA. This guide does not ship that login
configuration.

**The trust policy and the permissions policy together.** Two IAM
policies define the breakglass role:

- **Permissions policy** (`examples/bookstore-platform/hotfix/
  breakglass-iam-policy.json`): what the role can DO. Broad service
  access in the platform's regions; IAM limited to repairing the
  platform's own roles; explicit Deny on CloudTrail management,
  Organizations and billing, and on creating any credential or
  principal (users, access keys, roles, managed-policy versions) that
  would outlive the session.
- **Trust policy** (a separate document, in Terraform): who can
  ASSUME the role. Only Vault's IAM principal is allowed, and the MFA
  gate is not here. Vault calls `sts:AssumeRole` with its own
  long-lived credentials, and that call carries no MFA context, so an
  `aws:MultiFactorAuthPresent: true` condition would block Vault itself.
  The session length is a role setting: the role's maximum session
  duration is one hour.

The TTL is enforced **twice**: Vault's TTL (`default_sts_ttl` and
`max_sts_ttl`, both one hour) and the role's maximum session duration.
Defense in depth: if Vault's lease tracking fails, the IAM credentials
still expire.

**Cleanup vs forgetting: the half-life of orphaned resources.** A
breakglass session that creates a temporary EC2 instance, an S3
bucket, a snapshot: those resources have **no built-in
expiration**. (IAM users, access keys and roles are the worst kind of
ghost, because they are credentials. The breakglass policy denies
creating them outright; the cleanup checklist still checks.) The
cleanup checklist
(`examples/bookstore-platform/hotfix/cleanup-after-breakglass.md`)
is the **only** thing that removes them. A team that skips cleanup
accumulates "ghost resources": unattributable IAM users from 6
months ago; EC2 instances no one remembers creating; S3 buckets
with bad permissions.

**The "breakglass became normal" anti-pattern's mechanics.** Each
breakglass assumption should page on-call and post to
`#bookstore-platform-audit`; this guide does not ship that alerting. The
quarterly review:

1. Counts assumptions per quarter (the team-level KPI).
2. Reads the postmortem for each.
3. Cross-references the postmortem's "what would have made
   breakglass unnecessary?" action items.
4. Checks: was the action item shipped?

If the same team assumes breakglass 4 times in a quarter and the
postmortems list the same gap each time, the gap is real. The
quarterly review treats this as a process bug, not a people bug:
the team gets the time + tooling to fix the gap.

## Production notes

> **In production:** **The "hotfix became normal" anti-pattern is the
> #1 signal that the team's pipeline investment is overdue.** If your
> team ships > 1 hotfix per week, the pipeline is too slow / too
> flaky to trust; the team has rationally chosen the fast-path as
> default. The quarterly review's metric (hotfix PRs per author)
> is the canary; > 4 per quarter for any individual is a code-yellow
> conversation. The fix is **CI investment**, not "be more careful".

> **In production:** **The "I used breakglass and forgot to clean
> up" footgun.** The breakglass credentials expire at the TTL. The artifacts the
> breakglass session created (IAM users,
> snapshots, EC2 instances, S3 buckets) persist forever. The 24-
> hour cleanup checklist (`examples/bookstore-platform/hotfix/
> cleanup-after-breakglass.md`) is non-negotiable; the platform
> team's audit MUST sign it off.

> **In production:** **The hotfix lane is the ESCAPE HATCH, not
> the HIGHWAY.** The discipline a senior platform engineer brings
> to a P0 is "could this be a rollback?" before "let me hotfix
> this". Junior engineers gravitate toward hotfix because forward
> momentum feels productive; rollback feels like failure. The
> mentorship is the discipline transfer: "rollback first; hotfix
> only when rollback won't work".

> **In production:** a standing `cluster-admin` binding is the anti-pattern.
> It never expires, nobody notices it, and the audit log cannot tell an
> emergency from routine use, because the same user appears in both. Find
> them with the query in step 8b on a schedule, and treat each line it prints
> as a finding until someone names the reason. Members of `system:masters`
> cannot be revoked by removing bindings, so a review of bindings does not
> reach them ([RBAC good
> practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)).

> **In production:** the API server refuses a token or a certificate request
> for less than ten minutes, so a break-glass credential cannot be cut to one
> minute at request time. Expiry is also not exact: a token works for up to a
> minute past its `exp` (step 8h). The realistic window is about eleven
> minutes for a token and ten for a certificate, so size a drill for that.
> When access must stop earlier, remove the binding (step 8g). A token
> bound to a Secret can also be cut off alone by deleting the Secret (cited,
> not run).

> **In production we did not build:** a formal change-management
> board (CAB). GitHub PR review serves as the change-management record;
> ITIL-style CABs layer on top for HIPAA or PCI-DSS shops. Also not
> built: auto-revert on hotfix metric regression through an Argo Rollouts
> AnalysisRun (per-hotfix manual checks are fine at low volume, but
> high-frequency shops should invest here); sealed audit-log replication
> to a separate AWS Organizations account; a scheduled sweep of expired
> break-glass bindings; and an alert on the first use of the in-cluster
> break-glass identity (the lab reads the audit log by hand). The
> `bookstore-platform-admin` ClusterRole in the platform-base example is
> a standing grant: whoever is bound to it holds it until the binding is
> removed. The break-glass grant in steps 8a to 8k is the alternative to
> widening it, so do not bind it to `cluster-admin` for an incident. Its gate
> is membership of the Keycloak group that maps to it
> ([Part 13 ch.04](../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md)).
> Full session recording is not built; the Slack thread and CloudTrail
> stand in for it.

## Quick Reference

```sh
# DECLARE in #bookstore-platform-status:
#   "DECLARING HOTFIX — INC-<ID> P0
#    Approver: <HANDLE>
#    Cleanup-owner: <HANDLE>"

# BRANCH + FIX
git checkout -b hotfix/INC-<ID>-<DESC>
# ... surgical fix; ONE concern; <50 lines preferred
git commit -m "hotfix: ..."
git push origin hotfix/INC-<ID>-<DESC>

# OPEN PR; add `hotfix` label
gh pr create --title "HOTFIX: ..." --body "..."
gh pr edit <PR> --add-label hotfix
gh pr checks <PR> --watch       # ~3 minutes; checks only, nothing is built yet

# APPROVER admin-merges (only after the declaration); the merge builds
# and signs from the merge commit, then opens the GitOps digest-bump PR
gh pr merge <PR> --admin --squash

# APPROVER merges the GitOps digest-bump PR; Argo CD syncs on that merge.
# Manual sync only if the webhook is missed. Never with --prune.
argocd app wait <APP> --health --sync

# VERIFY metric recovered

# CLEANUP PR within 24h (full pipeline)
git checkout -b cleanup/INC-<ID>-tests
# ... add the regression test and docs
gh pr create

# POSTMORTEM within 48h
cp examples/bookstore-platform/runbooks/postmortem-template.md \
   postmortems/INC-<ID>.md

# (BREAKGLASS, only when standard role can't do it)
vault read aws/sts/breakglass-emergency role_session_name=<HANDLE>  # MFA login first; 1-hour session
# ... do the work; keep a side-channel log in Slack thread
# After: cleanup-after-breakglass.md (24h);
#        postmortem includes breakglass sections.
```

The grant inside the cluster (steps 8a to 8k) has a Role in one namespace, a
binding with an expiry annotation, and a credential that ends. The
certificate form is shown because only file paths reach the command line. The
token form is in step 8d. `breakglass-binding.yaml` is a RoleBinding that you
write as in step 8d or 8e, with your own names and expiry time.

```sh
# BREAKGLASS IN THE CLUSTER (kind or any cluster; Role in one namespace)
kubectl -n <NS> apply -f breakglass-binding.yaml   # has an expires annotation
kubectl certificate approve <CSR>                  # expirationSeconds >= 600
kubectl config set-credentials <USER> --client-certificate=<CRT> \
  --client-key=<KEY> --embed-certs=true --kubeconfig <KUBECONFIG>
# A token works for up to a minute past its exp; a certificate stops at its end.

# AFTER: remove the binding, do not wait for expiry
kubectl -n <NS> delete rolebinding <BINDING>

# SWEEP expired bindings, and CHECK nobody holds a standing cluster-admin
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY"
```

The full procedure lives in `examples/bookstore-platform/hotfix/
HOTFIX-RUNBOOK.md`. The breakglass IAM policy is in
`examples/bookstore-platform/hotfix/breakglass-iam-policy.json`. The
post-breakglass cleanup checklist is in
`examples/bookstore-platform/hotfix/cleanup-after-breakglass.md`.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **The chapter calls the four-gate decision (flag flip → rollback → hotfix →
   diagnose) the first 60 seconds of incident response. Why is this order
   load-bearing?**
    <details><summary>Show answer</summary>

    The order is flag flip (as fast as your flag delivery, measured in 15.08;
    it changes the least) → rollback (2-5min) → hotfix (5-8min CI fast path) →
    diagnose (open-ended). Each later step changes more and consumes more
    discipline-debt, so you only take it if the prior step doesn't apply. A team that jumps to
    "hotfix" without first asking "could a flag flip mitigate?" wastes the
    smallest change available: every saved minute is customer impact
    avoided. Diagnose is the last resort because you're
    explicitly admitting you don't yet know the fix; that's the longest path
    and the one with the most uncertainty.

    </details>

2. **An on-call engineer SSHs into a CI runner, manually pushes a hotfix image
   bypassing CI, applies it via `kubectl set image`, and silences the alert.
   Production is fixed. What broke from the chapter's perspective and what's
   the recovery?**
    <details><summary>Show answer</summary>

    The "hotfix that broke audit trail" scenario. The action sequence violated three disciplines simultaneously: (1) bypassed CI signing, so the image is unsigned; the signature check in [Part 15 ch.03](03-image-signing-and-provenance.md) should have rejected it (and didn't, meaning either the policy isn't enforcing in prod or admission was bypassed too); (2) bypassed GitOps, so the cluster state drifted from Git; Argo CD will fight the manual change at next sync; (3) bypassed the audit trail, so there's no record of who did what when. The chapter's discipline: use the hotfix lane (CI fast-path: lint, unit and Trivy scan on the PR, then build, cosign sign, push, the GitOps digest PR and Argo CD sync after the merge, 5-8 min). It bypasses the SLOW gates while keeping the safety-critical ones. Recovery: open the cleanup PR within 24h that codifies the change in Git, run the drift-check to import or delete any orphan resources, rotate any secrets the engineer touched, write the postmortem explaining why the disciplined hotfix lane wasn't used.

    </details>

3. **The breakglass IAM role has broad admin but an explicit Deny on
   CloudTrail stop/delete. Why is the deny specifically on the audit log?**
    <details><summary>Show answer</summary>

    The audit log is the only record of what the breakglass user did. If the
    breakglass role could stop CloudTrail, an attacker (or a mistaken operator)
    could disable logging, do anything, and there'd be no forensic trail. The
    same logic applies to deleting the audit/backup buckets, modifying
    Organizations/Billing, and any other "tamper with the auditor" capability.
    The discipline: even broad admin cannot tamper with the audit log. The
    trade-off: a real emergency where CloudTrail itself is misbehaving
    (extremely rare) requires escalation outside breakglass to root-account
    access, which has its own controls. The chapter's pattern guarantees that
    every breakglass action is recoverable in postmortem.

    </details>

4. **A team's hotfix-PR rate goes from 2/quarter to 6/quarter. What does the
   chapter say is the right response, and what's the wrong response?**
    <details><summary>Show answer</summary>

    **Wrong response**: tighten the hotfix process to make it harder to use
    (more gates, more approvals). This is treating the symptom: engineers will
    route around the friction. **Right response**: treat the rate as a signal
    that the normal CI pipeline has a problem. The fix is unsexy: parallelize
    tests, cache dependencies (Go modules + Docker buildx GHA cache), remove
    flakes, shorten the integration suite. > 4 hotfixes/quarter per author is a
    "code-yellow" conversation; > 8 is "code-red conversation about pipeline
    speed / process gaps." The hotfix lane is the escape hatch, not the
    highway; if it becomes the highway, the team has lost the discipline that
    makes the highway safe.

    </details>

5. **Hands-on extension: execute the hotfix lane runbook against a synthetic
   P0 in a test cluster (a deliberately broken catalog deploy). Time it
   end-to-end and capture every artifact required for the postmortem.**
    <details><summary>What you should see</summary>

    The fast-path's length depends on the pipeline. The chapter's illustrative
    split is lint, changed-package unit tests, the scan, then build, sign and
    push. The Argo CD sync is quick when the webhook fires. How long mitigation
    takes from page to cleared alert is for your own drill to measure; this
    chapter gives no measured figure. Required artifacts: (1) the hotfix PR
    with the explicit "P0 hotfix" label and a link to the incident ticket; (2)
    Slack declaration in `#bookstore-platform-status` with the
    `@platform-admins` approver named; (3) cosign signature in Rekor for the
    hotfix image; (4) the cleanup PR opened within 24h that restores the
    dropped tests and adds the missing test that would have caught the bug. The
    drill exposes runbook gaps: every "where's the breakglass procedure?"
    moment is a runbook revision.

    </details>

6. **An engineer says the break-glass token expires in ten minutes, so there
   is no need to remove the RoleBinding afterwards. What is wrong?**
    <details><summary>Show answer</summary>

    Expiry is a clock, and a clock is the wrong control when access must stop
    now. Step 8g shows it: the certificate had not reached its end, and it
    was refused as soon as its group binding was deleted. A token works for
    up to a minute past its `exp` (step 8h), and the docs say an unbound
    token cannot be revoked alone, so the binding is the lever that acts at
    once. A token bound to a Secret can be cut off by deleting the Secret, but
    the lab did not use one, and the binding still covers every credential
    the identity holds. A
    binding left behind also stays attached to the ServiceAccount's name, and
    RBAC matches subjects by name. The next token minted for that name by
    anyone who can create tokens is live authority again. That is how a
    break-glass grant turns into a standing one. The lab did not mint the
    second token; this part follows from the binding's subject.

    </details>

7. **After the window, an old token and an old certificate are both used. What
   does the audit log show for each?**
    <details><summary>Show answer</summary>

    The same thing for both: a 401 with `user=(none)` and the client's user
    agent (step 8i). The API server rejects an expired credential before the
    request has a user, so the entry names no one and cannot say whether a
    token or a certificate expired. A 403 does name the user, but an expired
    credential never reaches authorization. So a reviewer finds the misuse by
    the pattern of 401s in time, from the user agent and source address, not
    by the break-glass name. The log also holds no copy of the token: a
    search for its value found 0 matches.

    </details>

## Further reading

- **[Google SRE Book ch.8: "Release Engineering"](https://sre.google/sre-book/release-engineering/)**:
  the foundational separation of "deploy" from "release" + the
  emergency-change discipline.
- **[Atlassian: "Incident Management"](https://www.atlassian.com/incident-management/incident-response)**:
  the incident-response model the Bookstore Platform's hotfix
  declaration shape borrows from.
- **[Vault AWS Secrets Engine](https://developer.hashicorp.com/vault/docs/secrets/aws)**:
  the STS-credentials-on-demand mechanism the breakglass role
  uses.
- **[AWS: CloudTrail best practices](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/best-practices-security.html)**:
  the audit-trail tamper-resistance the policy's `DenyCloudTrailManagement`
  SID protects.
- **[GitHub: "Protected branches" + Bypass](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches)**:
  the admin-merge mechanism the hotfix lane uses.
- **[Google SRE Book, "Managing Incidents"](https://sre.google/sre-book/managing-incidents/)**:
  the incident practice this lane sits inside.
- **[AWS IAM, policy evaluation logic](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html)**:
  why an explicit Deny holds against any Allow.
- **[AWS STS, AssumeRole](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html)**:
  the call Vault makes, and where MFA context comes from.
- **[AWS IAM, update role settings](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_update-role-settings.html)**:
  the role's maximum session duration.
- **[AWS CloudTrail, LookupEvents](https://docs.aws.amazon.com/awscloudtrail/latest/APIReference/API_LookupEvents.html)**:
  management events only.
- **[Vault AWS secrets engine API](https://developer.hashicorp.com/vault/api-docs/secret/aws)**:
  the `default_sts_ttl` and `max_sts_ttl` role settings.
- **[GitHub CLI, `gh pr merge`](https://cli.github.com/manual/gh_pr_merge)**:
  the `--admin` flag.
- **[Argo CD, webhooks](https://argo-cd.readthedocs.io/en/stable/operator-manual/webhook/)**:
  how a push starts a refresh sooner than the timer.
- **[Sigstore, transparency log](https://docs.sigstore.dev/logging/overview/)**:
  what Rekor records for a signature.
- **[Kubernetes: kubectl create
  token](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_create/kubectl_create_token/)**:
  the `--duration` flag, and that the server may return a different lifetime.
- **[Kubernetes: TokenRequest
  validation](https://raw.githubusercontent.com/kubernetes/kubernetes/master/pkg/apis/authentication/validation/validation.go)**:
  the source of the ten-minute minimum, as a code reference.
- **[Kubernetes: managing service
  accounts](https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/)**:
  short-lived tokens, no central record of them, and revoking by re-creating
  the ServiceAccount.
- **[Kubernetes: certificate signing
  requests](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)**:
  `expirationSeconds`, its minimum of 600, the client signer, and when
  requests are garbage-collected.
- **[Kubernetes: issue a certificate for an X.509
  client](https://kubernetes.io/docs/tasks/tls/certificate-issue-client-csr/)**:
  `CN` as the user and `O` as the group.
- **[Kubernetes: using RBAC
  authorization](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)**:
  roles, bindings, the `cluster-admin` role and escalation prevention.
- **[Kubernetes: RBAC good
  practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/)**:
  avoiding `cluster-admin`, and `system:masters`.
- **[Kubernetes: kubectl auth
  can-i](https://kubernetes.io/docs/reference/kubectl/generated/kubectl_auth/kubectl_auth_can-i/)**:
  `--list`, as step 8d uses it.
- **[Kubernetes: auditing](https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/)**:
  audit levels, stages and the policy file.
- **[Kubernetes: audit event
  fields](https://kubernetes.io/docs/reference/config-api/apiserver-audit.v1/)**:
  the user, the annotations and the request body in each entry.
- **[kind: auditing](https://kind.sigs.k8s.io/docs/user/auditing/)**: turning
  on the API server audit log in a kind cluster.
- **[Amazon EKS: control plane
  logs](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html)**:
  the `audit` log type is off by default on EKS.
- **[Kubernetes: service account token
  claims](https://raw.githubusercontent.com/kubernetes/kubernetes/master/pkg/serviceaccount/claims.go)**
  and **[go-jose: claim
  validation](https://raw.githubusercontent.com/go-jose/go-jose/main/jwt/validation.go)**:
  the code behind the one-minute leeway on a token's `exp`, as code
  references.
