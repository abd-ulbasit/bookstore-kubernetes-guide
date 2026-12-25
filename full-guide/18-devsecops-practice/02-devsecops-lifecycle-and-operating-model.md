# The DevSecOps lifecycle and operating model

> A security control sits at one stage of delivery and is read by one team,
> and the work fails at the handoffs between them. This chapter maps the
> Bookstore's controls onto the stages, rolls one policy out from a warning to
> a block, and sets down who may override it and who approves an exception.

**Estimated time:** ~40 min read · ~15 min hands-on (the lab is scripted)

**Prerequisites:**
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md):
the registry and the review checklist ·
[Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md):
audit before enforce ·
[Part 02 ch.06](../02-networking/06-network-policies.md): default-deny network
policies ·
[Part 07 ch.03](../07-delivery/03-cicd-pipeline.md): the CI/CD pipeline ·
[Part 00 ch.08](../00-foundations/08-security-foundations.md): the threat
matrix

**You'll know after this:**

- name the seven stages of the DevSecOps lifecycle, say which Bookstore
  control answers each, and trace a runtime finding back into the pipeline
- walk one threat through the admission, network, mesh and runtime layers, and
  spot the one-layer-assumed-to-cover-another failure
- map the guide's controls onto the seven tenets of NIST SP 800-207, and say
  why the mapping is the guide's reading
- roll one policy out from a guardrail to a gate, and say who may override
  each control
- approve, record, expire and revoke an exception, and write a blameless
  security postmortem entry
- say what a security champion does, which Team Topologies mode fits which
  handoff, and which changes need a full review

<!-- tags: devsecops, lifecycle, shift-left, shift-right, defence-in-depth, zero-trust, guardrail, exceptions, champions, postmortem, kyverno -->

## Why this exists

[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md)
keeps the controls true from the technical side: a threat model that is
reread, a registry of exceptions with dates, and a checklist a new service
passes. What it does not give you is the map that ties those pieces together
stage by stage, or the people who own each handoff. Nobody owns that map by
default. A team can have a strong admission policy and still ship an image
that skipped the scanner, because each stage assumed the one before it had
done the check.

This chapter supplies the map and the people half. The first sections name
the stage where each control is enforced, the chapter that teaches it, and the
owner who reads its output, and they close the loop from a runtime finding
back to the pipeline. The middle sections cover how layers combine, how a
guardrail becomes a gate, who may override it, and how a team asks for an
exception. The hands-on runs the rollout on a kind cluster.

## Mental model

The lifecycle has seven stages. The names come from the NIST NCCoE DevSecOps
notional reference model, the source this chapter uses for the stage list
([NIST NCCoE, notional reference model][nccoe]).

- **Plan.** Decide what the system is, what can go wrong with it, and which
  controls answer each threat.
- **Develop.** Write the code and its configuration, with checks that run on
  the developer's branch.
- **Build.** Turn the source into an image, and record what the image
  contains.
- **Test.** Check the built artefacts against policy before they can be
  released.
- **Release.** Attach trust to the artefact: a signature and provenance.
- **Deploy.** Let the cluster admit the workload, or refuse it.
- **Operate.** Watch the running system, triage what it reports, and feed
  the result back.

Three activities do not belong to any one stage. The NIST model calls them
persistent services: Continuous Improvement, Security and Monitoring. They run
across all seven stages at once. Security is not a gate at the end of Test,
and monitoring is not only something Operate does.

The model names the phases. It does not name Kubernetes controls, and it does
not say which tool does which check. The table below is the guide's own map.

A stage is finished when it leaves a record that the next stage can read. A
scan that prints to a log nobody opens is not a record. A scan that writes a
report the deploy step checks, or a signature the admission step verifies,
is one. If a stage's output is not read by any later stage, and no person is
named to read it, the control is decoration.

The stages also differ in who acts on a failure. A failed Develop check goes
back to the developer who pushed the branch. A failed Deploy check goes back
to the team that owns the namespace, and a refusal there can need a decision
from the platform team. A finding from Operate can arrive long after the
change that caused it. Each stage needs a named owner for its failures, or
the failures pile up in a queue that no one is paid to clear.

## Threats and controls

The threats here belong to the lifecycle as a practice. Each one is a way the
security work quietly stops being true even when every individual control is
installed and working.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A control lives in one stage and is assumed to cover another | A stage-by-stage map that names the stage enforcing each control and the stage that reads its output | The map below, and [threat modelling as a habit](../05-security/09-running-security-on-a-platform-team.md#threat-modelling-as-a-habit) in 05.09 |
| One layer is assumed to cover another, so a pod that passed admission still reaches a service it should not | Defence in depth: judge each layer by the path it closes | [Defence in depth on one threat](#defence-in-depth-on-one-threat), and Part 4 of the hands-on |
| A warning nobody reads | A guardrail that turns into a gate on evidence, and a report a named person reads | [Guardrail versus gate](#guardrail-versus-gate) and [05.07](../05-security/07-admission-control-and-policy-as-code.md#audit-before-enforce) |
| A gate that blocks with no override path, or an override with no record | An exception route with a human approver and a record that carries a reason, an owner, an approver and a date | [Exceptions](#exceptions-approval-and-escalation), and the [registry](../05-security/09-running-security-on-a-platform-team.md#exceptions-with-an-expiry-date) in 05.09 |
| An exception that outlives its reason | A check that reads the date, because the engine does not | Step 20 of the hands-on |
| A finding at runtime that never reaches the pipeline | A loop that sends runtime findings back to the threat model and to a new CI rule or policy | The shift-right loop below, and [05.08](../05-security/08-audit-detection-and-incident-response.md) |

## The lifecycle, stage by stage

Each stage below has one Bookstore control that answers it, and the chapter
that teaches that control.

### Plan to Operate, with the Bookstore's controls

| Stage | Bookstore control | Owned by |
|---|---|---|
| Plan | Threat model and review checklist | [00.08](../00-foundations/08-security-foundations.md), the [threat model](../05-security/09-running-security-on-a-platform-team.md#threat-modelling-as-a-habit) and [checklist](../05-security/09-running-security-on-a-platform-team.md#security-review-checklist-for-new-services) in 05.09, and [18.01](01-threat-modelling-as-a-method.md) |
| Develop | Gitleaks, TruffleHog, Semgrep, gosec and govulncheck, run as the `ci/scan.sh` stages `gitleaks`, `trufflehog`, `semgrep`, `gosec` and `govulncheck` | [07.03](../07-delivery/03-cicd-pipeline.md) |
| Build | hadolint, Dockle, Syft for the SBOM, Grype, Trivy | [07.03](../07-delivery/03-cicd-pipeline.md), [05.03](../05-security/03-supply-chain.md) |
| Test | KubeLinter, kubesec, Trivy config, Conftest with `opa test`, ZAP baseline | [07.03](../07-delivery/03-cicd-pipeline.md) |
| Release | Sign the digest keyless, and attach SLSA provenance | [07.03](../07-delivery/03-cicd-pipeline.md), [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) |
| Deploy | Admission: Pod Security, Kyverno and ValidatingAdmissionPolicy, and a default-deny NetworkPolicy | [05.02](../05-security/02-pod-security.md), [05.07](../05-security/07-admission-control-and-policy-as-code.md), [02.06](../02-networking/06-network-policies.md) |
| Operate | Audit logs, Falco with Falcosidekick, Trivy Operator, and the exceptions registry with its expiry stage | [05.08](../05-security/08-audit-detection-and-incident-response.md), [05.09](../05-security/09-running-security-on-a-platform-team.md) |

Each stage has an owner who reads its output. The pipeline stages are read by
the developer who pushed the branch. The admission stage is read by the
platform team. The Operate stage is read by whoever triages the queue. When
the owner of a stage is not named, its output is a warning nobody reads.

The Plan stage also depends on the threat model being reread when the system
changes, and [18.01](01-threat-modelling-as-a-method.md) covers that review in full. How
to measure whether the loop below closes is [18.03](03-maturity-drivers-and-metrics.md).
The people half of the model, the champions and the approvers who own the
handoffs, is the second half of this chapter.

### The shift-right loop

The lifecycle runs left to right, from Plan to Operate. The loop runs back. A
runtime finding that the pipeline did not catch is a signal, and it goes to
two places.

- **Back to Plan.** A Falco alert, an audit finding or a policy-report drift
  is an event that reopens the threat model. The model lists its own reread
  triggers, and a new event is one of them. See the
  [threat modelling section](../05-security/09-running-security-on-a-platform-team.md#threat-modelling-as-a-habit)
  of 05.09.
- **Into the pipeline.** The same finding becomes a new CI rule, or a new
  admission policy, so the next build fails for the same reason. The pipeline
  is where the fix becomes permanent.

```mermaid
flowchart LR
  Pl[Plan] --> Dev[Develop] --> Bld[Build] --> Tst[Test]
  Tst --> Rel[Release] --> Dpl[Deploy] --> Ops[Operate]
  Ops --> F[Falco alerts]
  Ops --> A[Audit findings]
  Ops --> PR[Policy-report drift]
  F --> Pl
  A --> Pl
  PR --> Pl
  F --> G[New CI rule or new policy]
  A --> G
  PR --> G
  G --> Dev
```

The loop is only real when one of its findings has changed something. The lab
shows one, from the third kind in the diagram. In step 11 the policy report
lists `p18-02-team-b/legacy-batch fail`. The workload was already running
before the policy existed, so the gate never saw it at admission. The report
evaluated it anyway, and the finding is of the kind the loop sends back to
Plan. A team that reads that line has two decisions to make. It can fix the
workload, as step 12 does, or it can record an exception with a reason and an
expiry, as steps 17 and 18 do. Either way the finding leaves the queue with a
record. If the same kind of workload keeps appearing, the rule itself is the
thing to change, and that change goes into the pipeline.

A finding that goes back only to Plan leaves a threat model that changes while
the next build repeats the same mistake. A finding that goes only to the
pipeline leaves the threat model describing a system that no longer exists.
The loop needs both arms. Each finding should record which arm it took: a
short note in the threat model, or a new rule in the pipeline with the
finding's identifier in its commit message. The record is what lets a later
reviewer see that the loop ran.

The alerts that feed this loop are taught in
[05.08](../05-security/08-audit-detection-and-incident-response.md), with
Falco and the Trivy Operator. This chapter does not repeat that material. It
says where the alerts go after they fire. The lab here runs neither tool, so
the Falco and audit arms of the diagram are cited, not run.

## Defence in depth on one threat

Take one threat and walk it through every layer this guide teaches. The
threat is a compromised pod in `team-b` that opens a connection to the ledger
service in `team-a`. The intruder is an ordinary workload, so every layer that
checks a pod on its own terms admits it. Only a layer that checks the
connection can stop it.

### The threat and the layers

The table asks one question of each layer: what does it do against this
threat? The first three rows are run in this chapter's lab. mTLS and Falco
are cited to the chapters that teach them, and they are listed under
[Cited, not run](#cited-not-run).

| Layer | Taught in | What it does against this threat | In this lab |
|---|---|---|---|
| Pod Security `restricted` | [Part 05 ch.02](../05-security/02-pod-security.md) | Checks the pod's own fields. The intruder meets them, so it is admitted. It does not look at the connection. | Run |
| Kyverno gate | [Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md) | Checks the pod against the policy. The intruder names its image by digest, so the gate passes it. It does not look at the connection. | Run |
| NetworkPolicy | [Part 02 ch.06](../02-networking/06-network-policies.md) | A default-deny ingress policy, plus one allow, drops the intruder's connection to the ledger. | Run |
| mTLS | [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md) | Gives each workload a cryptographic identity, so the ledger knows who is calling. Identity alone does not deny the call. An AuthorizationPolicy does that. | Cited, not run |
| Runtime detection (Falco) | [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md) | Watches what a process does once the pod runs. It sees the connection after it has happened. | Cited, not run |

Only the NetworkPolicy row stops the connection, and it does so only after it
is applied. The other rows are not wasted. Each one closes a different path,
and this threat uses the network path.

### The failure: one layer assumed to cover another

The design assumed that admission covered the network. Both admission layers
were in place, so the intruder looked contained. It was not contained.

Step 24 of the lab is a deliberate failure, labelled that way in the
transcript. Before any NetworkPolicy exists, the namespace `p18-02-team-b` is
at `restricted`, the intruder pod is `Running` with a digest-pinned image, and
the policy report records `p18-02-team-b/intruder pass`. The request still
succeeds: the intruder gets `ledger-ok` back from the ledger in another
namespace.

The policy report was right. The pod met the policy. The mistake was reading a
pass as a statement that the workload is safe to reach. The admission layers
read the pod object. The connection is not in that object, so no admission
rule saw the request that mattered.

Step 25 adds a default-deny ingress policy and one allow for the ledger's
client. In step 26 the same request from the intruder fails with
`wget: download timed out` and exit 1, and the ledger client still gets
`ledger-ok`. Nothing about the pod changed between step 24 and step 26. Only
the network layer changed. The commands and the captured output are in Part 4
of the hands-on, and the same events are written up as a postmortem entry
[below](#a-worked-entry-the-intruder-that-reached-the-ledger).

The guide makes the same point about the supply chain.
[Part 05 ch.03][05-03] asks four different questions of an image: what is in
it, whether it is exactly what was built, who vouches for it, and whether the
cluster will refuse the rest. A pass on one is not a pass on another.
[Part 05 ch.05][05-05] says each of its layers is evidence of defence in
depth, not a replacement for the baseline. Here the same rule applies across
layers: a pass at one layer is not evidence about the layer that is missing.
The mesh adds a second network control, and [Part 11 ch.04][11-04] says it
complements NetworkPolicy and does not replace it. The lab does not run the
mesh. [How it works](#networkpolicy-is-additive-and-the-cni-enforces-it) says
why the network layer holds in the lab, and what a CNI that does not enforce
policy would do to the result.

## Zero trust, mapped to NIST SP 800-207

Zero trust is a set of rules for access. A request is not trusted because of
where it comes from. The intruder in this chapter sits inside the cluster
network, and a view that trusts anything inside the perimeter would call it
safe.

NIST Special Publication 800-207, *Zero Trust Architecture*, by Scott Rose,
Oliver Borchert, Stu Mitchell and Sean Connelly, was published in final form in
August 2020 (DOI 10.6028/NIST.SP.800-207). It is the reference this section
uses. The publication is on the [NIST CSRC site][nist].

### Tenets and the controls the guide already teaches

Section 2.1 of the publication lists seven tenets. The table gives each one,
abridged, with the guide control that answers it. The publication states the
tenets on printed pages 6 and 7. The mapping in the right-hand column is
this guide's own reading. The publication does not name Kubernetes objects, and
another author could map the same control to a different tenet.

| Tenet (section 2.1) | Guide control |
|---|---|
| 1. All data sources and computing services are resources. | Each namespace, workload and ServiceAccount is a named object that a policy can select and RBAC can grant. The [baseline](../01-core-workloads/01-pods.md#baseline) gives a workload that calls the API its own ServiceAccount, and [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) sets its RBAC. |
| 2. All communication is secured regardless of network location. | mTLS, [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md), gives each connection a workload identity and protects it in transit (cited, not run). A NetworkPolicy does not answer this tenet. It restricts who may connect and does not protect or authenticate the traffic. |
| 3. Access to each resource is granted per session. | Short-lived credentials. Cosign keyless trades a short-lived OIDC token for a certificate that lives minutes, so the pipeline holds no long-lived signing key ([Part 07 ch.03](../07-delivery/03-cicd-pipeline.md)). The least-privilege sentence of the tenet is where default-deny ingress NetworkPolicy, [Part 02 ch.06](../02-networking/06-network-policies.md), fits: a pod gets only the connections an allow names (run, step 26). |
| 4. Access is determined by dynamic policy. | The admission gate in [Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md) decides each create request against the policy as it stands. The lab runs one policy first as a warning (step 9) and then as a Deny (step 13). |
| 5. The enterprise monitors the posture of all assets. | Policy reports record what the gate found, on new workloads and on ones already running (step 11). Runtime detection, [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md), watches the processes on the node (cited, not run). |
| 6. Authentication and authorization are dynamic and strictly enforced before access. | RBAC, [Part 05 ch.01](../05-security/01-authn-authz-rbac.md), decides what each identity may do (step 16). In the mesh, an AuthorizationPolicy allows or denies a caller by identity, [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md) (cited, not run). |
| 7. The enterprise collects state to improve its posture. | Audit records, policy reports and the shift-right loop earlier in this chapter. A runtime finding goes back to the pipeline. |

The intruder shows which tenet was uncovered. The admission gate answers
tenet 4, and part of tenet 5. Until step 25, the lab had no
micro-segmentation (section 3.1.2 of the publication): nothing limited which
pods could reach the ledger. Tenet 2 stays cited, not run, because it needs
mTLS and the lab runs no mesh.

### Where the policy decision and enforcement points are

The publication's section 3 names three logical components. The policy engine
(PE) makes the trust decision. The policy administrator (PA) carries that
decision out by setting up or shutting down the connection. The policy
enforcement point (PEP) is where the access actually happens. The PE and the
PA together form the policy decision point (PDP). NIST also splits the system
in two: the control plane carries decisions, and the data plane carries
application traffic. Printed pages 9 and 10 give the detail.

The mapping below is the guide's reading of those components. The publication
does not state it.

- **Policy engine.** The Kyverno admission webhook, or the built-in
  ValidatingAdmissionPolicy. Both evaluate each create request against the
  rules and return a decision. The built-in form is stable since Kubernetes
  v1.30 ([Kubernetes docs][vap]).
- **Enforcement point for a create.** The API server. It admits or refuses the
  request on the engine's decision. This is the control plane.
- **Enforcement point for traffic.** The CNI. kindnet enforces the
  NetworkPolicy objects on the packets between pods. This is the data plane.
- **Policy administrator.** No single Kubernetes object plays this role. The
  closest fit is the path that changes the policy objects: the pull request
  that changes a policy, and the approver who grants an exception (steps 17
  and 18). This is the weakest part of the mapping. The approver is a person,
  and the guide does not automate that step.

The point of the split is that the decision and the enforcement can be in
different places. The Kyverno gate decides, the API server enforces, and the
CNI enforces again on the traffic. When one of them is missing, the others do
not make up for it. Step 24 shows that: the admission decision was pass, and
the network enforcement point had no policy to enforce.

Zero trust is not a finished state that a cluster reaches once. NIST says it
is "not a single architecture but a set of guiding principles". An enterprise
moves to it step by step, and most enterprise infrastructures run in a hybrid
mode that combines zero trust with a perimeter-based design (printed page
1). The guide's default-deny NetworkPolicy and its mesh mTLS are steps on
that path, not the end of it. The lab's default-deny covers one namespace.
The identity the guide uses for people and workloads is built later, in
[Part 13 ch.04][13-04], which replaces a toy JWT with Keycloak: humans use
OIDC, workloads use IRSA, and the mesh validates the JWTs.

## Guardrail versus gate

A guardrail tells the team that a change breaks a rule and lets the change
through. A gate stops the change. The engines in this guide share the same
action names for both, and the difference is one setting. The mechanism is in
[05.07](../05-security/07-admission-control-and-policy-as-code.md#audit-before-enforce),
which shows how Audit and Enforce are set on each engine. This chapter owns
the other question: when a guardrail has earned the right to become a gate,
and who may step around it.

Three layers in this guide use the same words. Pod Security Admission sets
`enforce`, `audit` and `warn` per namespace. Kyverno's ValidatingPolicy and
Kubernetes' own ValidatingAdmissionPolicy both use the actions `Warn`, `Audit`
and `Deny`. The CI job runs the same policy as a command and reads its exit
code. Each layer is seen by a different person, so the table below sets them
side by side.

### What warns, what blocks, who can override

| Control | What warns | What blocks | Who can override |
|---|---|---|---|
| Pod Security `enforce` (namespace label) | No | Yes: the Pod is rejected | The team deployer cannot relabel its namespace (step 16). The lab does not test the platform approver on labels. |
| Pod Security `warn` (namespace label) | Yes: a user-facing warning, and the request is allowed | No | Nothing to override |
| Pod Security `audit` (namespace label) | No: an audit annotation is added, and the request is allowed | No | Nothing to override |
| Kyverno ValidatingPolicy `Warn` | Yes: the warning goes back to the client, and the request is allowed (step 10) | No | Nothing to override |
| Kyverno ValidatingPolicy `Audit` | No: the result goes into the policy reports (step 11) | No | Nothing to override |
| Kyverno ValidatingPolicy `Deny` | No | Yes: the request is denied at admission (step 14) | A PolicyException. The platform approver can create one and the team deployer cannot (steps 16 to 18). |
| CI, `kyverno apply` | Its output | Exit 1 when a resource fails (step 3). Whether the job blocks is set by the CI config. | Whoever can edit the pipeline config. The lab does not test this. |
| Trivy ignore entry | No | No while the entry is honoured. After its `expired_at` date the finding counts again and can block. | Whoever writes the entry. The registry rules are in [05.09](../05-security/09-running-security-on-a-platform-team.md#exceptions-with-an-expiry-date). |
| NetworkPolicy | No: the policy spec has no warn setting | Traffic is refused once the network plugin enforces the policy (step 26) | Whoever can edit the policy. A policy has no effect without a network plugin that implements it. |

The rows for Pod Security `warn` and `audit`, for Trivy and for a network
plugin that does not enforce are cited, not run, in this lab. The sources for
the rest of the table:

- Pod Security Admission has three modes. `enforce` rejects the Pod, `audit`
  adds an audit annotation and allows it, and `warn` shows a user-facing
  warning and allows it. The modes are stable since Kubernetes v1.25
  ([Pod Security Admission][psa]).
- The Kyverno ValidatingPolicy `validationActions` field takes `Deny`, `Warn`
  and `Audit`. `Deny` and `Warn` may not be used together. `Warn` is reported
  to the client in HTTP `Warning` headers, and `Audit` is recorded in the
  reports ([CRD][vpol-crd], [Kyverno ValidatingPolicy][vpol]).
  Kubernetes' ValidatingAdmissionPolicy has the same three actions and the same
  rule that `Deny` and `Warn` may not be used together ([docs][vap]).
- `kyverno apply` exits 1 when a resource fails a policy. Its `--audit-warn`
  flag currently has no effect on ValidatingPolicy, and Kyverno tracks audit
  support for ValidatingPolicy in
  [issue 16485](https://github.com/kyverno/kyverno/issues/16485). So the CI job
  shows the failure, and the pipeline decides whether it stops.
- A PolicyException in the documented spec has no expiry field. The guide's
  expiry date is therefore a record and a check, not something the engine
  enforces. [Exceptions](#exceptions-approval-and-escalation) shows the check.

Step 16 of the lab asks seven questions, each as a named identity, and prints
yes or no. The team deployer may create Deployments in its own namespace and
may do nothing else of those: it cannot patch the policy, relabel its
namespace or create an exception. The platform approver may create an
exception, and may not patch the policy or ship a team's workload. Neither
identity changes the policy. That split of duties is the override model, and
the rest of this chapter depends on it.

### When a guardrail becomes a gate

A guardrail becomes a gate on evidence, not on a date someone likes. These
criteria are this guide's own rules, not an upstream standard. Move a policy
from Warn and Audit to Deny when the reports show every in-scope workload at
pass or at an approved skip, and not before. Announce the date, so the teams
that will be refused have time to fix their workloads.

The lab runs the rollout in this order, and each step number is in Part 2 of
the hands-on.

1. **Guardrail.** The policy starts at `[Warn, Audit]` (step 9). It warns and
   records, and it refuses nothing. A new tag-pinned Deployment is admitted
   with a `Warning:` line (step 10).
2. **Read the reports.** The reports list a workload that was already running
   before the policy existed (step 11). That is the point of Audit: the team
   learns what would fail under Deny while the change is still cheap.
3. **Fix, then check again.** The team changes its workload from a tag to a
   digest, and the reports show no `fail` (step 12).
4. **Gate.** One patch changes the actions to `[Deny, Audit]` (step 13). Audit
   stays on, so the report keeps recording every decision.
5. **Prove the refusal.** A tag-pinned Deployment is denied at admission, and
   the fixed one still applies (steps 14 and 15).

Four rules follow from the rollout. They are the guide's own.

- **Keep Audit on after Deny.** The report keeps every decision, so a later
  policy change can be checked against the same record.
- **Announce the date before the gate turns on.** A team that first meets the
  refusal in a failed deploy has no time left to fix its workload.
- **Know the way back.** Patching `validationActions` back to `[Warn, Audit]`
  is the same patch as step 13 with the list changed. The lab does not run the
  rollback, so it is listed under [Cited, not run](#cited-not-run).
- **Scope the policy with a `namespaceSelector`.** A gate that matches every
  namespace will also judge the cluster's own Pods, and a refusal there can
  stop the platform itself. One caveat from the lab: `kyverno apply` has no
  namespace labels, so a policy with a `namespaceSelector` evaluates nothing
  when it runs on the command line. The lab's pull-request copy of the policy
  drops the selector for that reason (step 2).

One more behaviour matters when you grant and revoke exceptions. Once an
exception is gone, every later write to the workload is judged against the
policy again, including a write that looks harmless. In step 22 the approver
deletes the exception, and the deployer's patch that only changes `replicas`
is refused with the same message as the image rule. The gate judges the whole
object on every write, not only the field that changed. A revoke therefore
blocks ordinary operations on that workload until its image is fixed. The team
should fix the image before the exception is removed, and the revoke should be
planned with the team that owns the workload.

## Champions, interaction modes and review tiers

The rollout above needs people on each team who read the reports and act on
them. The platform team cannot do that alone for every service. This section
covers the people who sit between the two, and the rule that decides which
changes need a full review.

### Security champions

The OWASP Security Culture project describes the role of a security champion
([OWASP Security Champions][owasp-champions]). The points that matter for this
guide are these:

- Champions "should be nominated, rather than assigned". A team member who
  wants the role is a better fit than a name on a list.
- Management agrees the role and the time it takes, "such as 20% of their
  role".
- A training programme for champions is useful.
- "1 security staff member may support 5 Security Champions". That is the
  source's figure, not a rule of this guide.
- A champion acts as a single point of contact for security on their team.
- The duties listed include threat modelling.

In this guide a champion has a narrower and concrete job. The champion
completes the
[security review checklist](../05-security/09-running-security-on-a-platform-team.md#security-review-checklist-for-new-services)
from 05.09 for their team's services. The champion brings any full-review case
to the platform team, and the platform team makes that decision. The override
rules in the table above stay with the approver, not with the champion. The
champion's review scope is this guide's own rule.

### Team Topologies interaction modes for security

Team Topologies defines three ways two teams can work together. Each is a
defined mode, not a general feeling about how the teams get on
([Team Topologies key concepts][tt]):

- Collaboration: "working together for a defined period of time to discover
  new things (APIs, practices, technologies, etc.)".
- X-as-a-Service: "one team provides and one team consumes something 'as a
  Service'".
- Facilitating: "one team helps and mentors another team".

The same source defines an enabling team type. An enabling team "helps a
Stream-aligned team to overcome obstacles. Also detects missing capabilities."
A security function that helps a product team ship safely does that job, which
is why this section reads security through the enabling idea. The mapping of
modes to security work below is the guide's reading, not something the source
states:

- **Collaboration** while a new policy is designed. The platform team and the
  team that will be judged by the policy work together for a fixed period, and
  then the policy is handed over.
- **Facilitating** for champions. The platform team helps and mentors the
  champions, so that each team can review its own services.
- **X-as-a-Service** for the registry and exceptions. The platform team
  provides the registry and the exception path as a service. Teams consume
  them without needing to know how the engine is set up.

[11.10](../11-advanced-production-patterns/10-platform-engineering.md) uses
Team Topologies for platform engineering. This section applies the same
vocabulary to the security function that sits beside each product team.

"Department of No" and "enablement" are two ways to describe the same choice.
The first is a security function that says no without a route to yes. The
second is one that makes the safe path the easy one. That is framing for this
chapter, not a claim from any upstream source. The exception route in the next
section is what turns a no into a route to yes.

### A risk-tiering rule: full review or light review

Not every change needs the same review. The guide's rule sorts changes into
two tiers. This rule is the guide's own, not an upstream standard. A change
gets a full review when it touches one of these triggers from the threat model
in
[05.09](../05-security/09-running-security-on-a-platform-team.md#threat-modelling-as-a-habit):

- an entry point: an ingress path, a port, or a new upstream the service calls;
- an identity: a ServiceAccount, a role binding, or a cloud identity;
- a secret or a data store the service reads;
- a base image, a dependency, or a language runtime version;
- a registry entry that names the service;
- an incident, or a finding the model did not name.

A change also gets a full review when it asks for a namespace below
`restricted`, or for an exception. Everything else is a light review. A light
review needs two things: the gates are green, and the champion's checklist is
complete. A full review goes to the platform team. The rule is written so that
a reviewer can tell from the change alone which tier applies, without a
meeting.

## Exceptions: approval and escalation

An exception says that one control does not apply to one workload, for a
stated reason and for a stated time. The
[registry in 05.09](../05-security/09-running-security-on-a-platform-team.md#exceptions-with-an-expiry-date)
is where the decision is written down. It keeps a namespace exception in
`security/namespace-exceptions.yaml`, with the fields `namespace`, `level`,
`reason`, `upstream`, `chapter` and `expires`. A Trivy ignore sits in
`.trivyignore.yaml` with an `expired_at` date. `make gates-registry` checks
both files, and the `expiry` stage of the Bookstore pipeline reads the dates
in its own scanner lists.

The registry has a gap. It has no owner or approver field and no approval
step, so the files do not show who decided. This chapter does not change the
registry files. It adds the human process around them: who asks, who agrees,
who alone can grant, what the record must hold, and who is told when a
decision runs out. On the cluster side the record is a Kyverno
PolicyException, and the hands-on runs it.

### The human half of the registry

Every exception takes the same six steps. These are the guide's own rules. No
upstream standard sets them.

1. **Request.** The owning team names the workload, the policy it wants
   exempted, the reason, and an end date no more than 12 months away.
2. **Champion.** The owning team's security champion confirms that the request
   is needed. Champions are nominated, not assigned, and act as the team's
   single point of contact for security ([OWASP][owasp-champions]).
3. **Grant.** A platform approver grants the exception. The platform approver
   is the only identity that can create it. The owning team cannot.
4. **Record.** The record carries the reason, the owner, the approver and the
   expiry. The next section shows where each one goes.
5. **Check.** A scheduled job reads the expiry date and reports any date that
   has passed.
6. **Renew.** A renewal is a new decision. It goes through steps 1 to 4 again.

### The record an approver writes, and the check that reads its date

The lab's record is a Kyverno PolicyException. A PolicyException names the
policy it exempts in `spec.policyRefs`. It says which resources it applies to
in `spec.matchConditions`, a list of CEL expressions. When a resource matches,
Kyverno skips the rule for it, and the report shows `skip` with the message
`rule is skipped due to policy exception: <namespace>/<name>`. Source: the
[Kyverno exceptions guide][exceptions] and
[the same guide on main](https://main.kyverno.io/docs/guides/exceptions/).

PolicyExceptions are disabled by default. Kyverno needs two flags to use them:
`enablePolicyException`, set to true, and `exceptionNamespace`, the namespace
where exceptions are accepted. The chart renders both from its own values, and
step 8 of the lab sets them with
`features.policyExceptions.enabled=true` and
`features.policyExceptions.namespace=p18-02-exceptions`. The chart turns those
into `--enablePolicyException=true` and `--exceptionNamespace=p18-02-exceptions`
on the Kyverno binaries.

The record is the one the approver applies in step 18. It sits in the exception
namespace and carries four annotations. The `reason` and `expires` names reuse
the two annotations that 05.09's namespace exceptions carry. The `owner` and
`approver` names are this chapter's convention, and Kyverno reads none of the
four. The complete manifest is in step 17 of the hands-on. This is the part
that matters:

```yaml
metadata:
  name: batch-import
  namespace: p18-02-exceptions
  annotations:
    security.example/exception-reason: "<why the image cannot be pinned yet>"
    security.example/exception-owner: "team-b"
    security.example/exception-approver: "<the approver's identity>"
    security.example/exception-expires: "<YYYY-MM-DD, within 12 months>"
spec:
  policyRefs:
    - name: require-image-digest
      kind: ValidatingPolicy
  matchConditions:
    - name: batch-import-in-team-b
      expression: "object.metadata.namespace == 'p18-02-team-b' && object.metadata.name.matches('^batch-import(-[a-z0-9]+)*$')"
```

The CEL condition names the namespace and a workload name pattern. It does not
match a label. A name is no safer than a label as such: the team writes the
Deployment manifest, so it chooses the name as well as any label. What limits
the exemption is the fixed namespace, the approver who reads the pattern before
approving it, and the expiry check. The pattern also has a limit. The suffix
group matches `batch-import` and the Pod names generated under it, and it
matches any other `batch-import-<anything>` as well. The team can therefore
create `batch-import-other` with a tag image and be exempt: under that prefix
the team can exempt itself. The approver reads the pattern, not only the
workload's name today, and a narrower pattern that matches only the generated
suffix shapes would shrink the gap. The lab shows that `report-export` is
refused, not that a differently named workload is.

Steps 17 to 23 of the hands-on run the whole path with two identities, a team
deployer and a platform approver:

- **Refused, and cannot self-approve (step 17).** The deployer applies
  `batch-import`, and the policy refuses it. The deployer then tries to create
  the exception and gets `Forbidden`.
- **Granted (steps 18 and 19).** The approver creates the exception, and the
  same Deployment is admitted. The report shows `batch-import skip`. A second
  tag-pinned workload from the same team, `report-export`, is still refused, so
  the exception covers only the one workload it names.
- **Expiry is a check, not a feature of the engine (steps 20 and 21).** The
  PolicyException spec has no expiry field, so Kyverno never reads
  `exception-expires`. The guide reads it with a script that a scheduled job
  runs. Step 20 runs the script and it passes. A real date cannot be waited for
  inside a lab, so the step then moves the annotation back one day. The script
  reports `lapsed: batch-import expired 2026-12-09, owner team-b` and exits 1.
  Step 21 applies a new version of the Deployment with the lapsed date still in
  place, and the engine admits it, because nothing in the engine compares the
  annotation with today. A lapsed exception is a finding that a check raises,
  not a warning the engine acts on. The same pattern, a check that reads the
  date and fails the run, is the expiry stage described in
  [05.09](../05-security/09-running-security-on-a-platform-team.md#exceptions-with-an-expiry-date).
- **Revoke (steps 22 and 23).** The approver deletes the record. The deployer's
  scale change is refused, because the rule applies again. The Pod that was
  already running keeps running. A revoke stops new admissions and does not
  touch what is running.

### Escalation

These rules are the guide's own. No upstream source sets them. A request goes
to the platform owner and the security lead when:

- the approver cannot decide within one working day;
- the exception is for a namespace below `restricted`;
- the request is for a third renewal.

## A blameless security postmortem

The Google SRE book defines a postmortem as "a written record of an incident,
its impact, the actions taken to mitigate or resolve it, the root cause(s), and
the follow-up actions to prevent the incident from recurring". A blameless one
"must focus on identifying the contributing causes of the incident without
indicting any individual or team". Source:
[SRE book, chapter 15][sre-pm].

The general blameless practice is taught in
[13.12](../13-grand-capstone-bookstore-platform/12-day-2-runbook-on-call-dr-chaos.md)
and in
[15.10](../15-day-to-day-production-ops/10-incident-response-and-on-call.md).
This section does not repeat it. It adds what a security postmortem needs: each
entry says which layer stopped the attempt and which layer did not. A security
incident that gets a blameless review still fails if nobody records which
control was the gap.

### The template

Every security postmortem has these fields, in this order. The template is the
guide's own.

- **Impact.** What the attacker could reach or change, and what the attacker
  actually reached or changed. Say which, in plain words.
- **Timeline.** Each step with the command output that shows it. Paste the
  output, do not summarise it.
- **Contributing causes.** The conditions that let the attempt through. Name
  the control and its configuration. Do not name a person.
- **The layer that stopped it.** The control that refused or detected the
  attempt, with the evidence for it.
- **The layer that did not.** The control that should have stopped the attempt
  and did not, and the reason it did not.
- **Action items.** Each item is one of three things: a control change, a
  registry entry, or a test.

### A worked entry: the intruder that reached the ledger

This is a drill on a lab cluster, not a real incident. The intruder is a Pod
that the lab deploys on purpose, in a kind cluster built for the guide. No
system was attacked. The entry is built only from the lab's steps 24 to 26.

**Impact.** A Pod named `intruder`, in namespace `p18-02-team-b`, reached the
ledger in `p18-02-team-a` and got an answer from it. The ledger accepted the
request from another namespace. The drill shows what the attacker could do,
not what a real attacker did.

**Timeline.** Step 24 checks the namespace label and the Pod. The Pod is running
with a digest-pinned busybox image, and the report marks it `pass`. Then the
request goes through.

```bash
kubectl get ns p18-02-team-b -L pod-security.kubernetes.io/enforce
kubectl -n p18-02-team-b get pods -l app.kubernetes.io/name=intruder -o custom-columns=PHASE:.status.phase,IMAGE:.spec.containers[0].image
reports | grep intruder
```

<!-- gate: output -->
```text
NAME            STATUS   AGE    ENFORCE
p18-02-team-b   Active   2m6s   restricted
PHASE     IMAGE
Running   busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
p18-02-team-b/intruder pass
```

```bash
req p18-02-team-b intruder
```

<!-- gate: output -->
```text
ledger-ok
```

Step 25 adds the missing layer. A default-deny ingress policy closes ingress to
every Pod in `p18-02-team-a`, and one allow lets only the ledger client reach
the ledger. Step 26 runs the same two requests again. The intruder is refused,
and the ledger client is not.

```bash
req p18-02-team-b intruder; echo "exit=$?"
```

<!-- gate: output -->
```text
wget: download timed out
command terminated with exit code 1
exit=1
```

```bash
req p18-02-team-a ledger-client; echo "exit=$?"
```

<!-- gate: output -->
```text
ledger-ok
exit=0
```

**Contributing causes.** No namespace had a NetworkPolicy at the time of the
attempt. This was deliberate in the lab, so the drill could show the gap. Every
Pod could reach the ledger from any namespace. The intruder's image was pinned
by digest, and its Pod met `restricted`, so the admission layers had nothing to
refuse.

**The layer that stopped it.** None, at the time of the attempt. After step 25,
default-deny ingress stopped the intruder, and the ledger client still got
through. A NetworkPolicy only works where the cluster's network plugin enforces
it. The kind cluster in this guide uses a plugin that does. See the
[Kubernetes NetworkPolicy docs][netpol].

**The layer that did not.** Pod Security at `restricted`, in `enforce` mode,
and the Kyverno gate both admitted the Pod. They check the Pod's shape and its
image digest. They do not check which Pods may call which. The gap was one
layer, network reach, and the admission layers were not built to close it.
Pod Security admission is described in the [Kubernetes docs][psa].

**Action items.**

- *Control change.* A namespace template that creates the namespace at
  `restricted` and adds a default-deny ingress policy. Every new team namespace
  is created from it. The template creates no workload, so the
  [baseline](../01-core-workloads/01-pods.md#baseline) applies to each Pod that
  lands in the namespace later. Here it is for a new team called `team-c`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: team-c
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: team-c
spec:
  podSelector: {}
  policyTypes:
    - Ingress
```

- *Test.* The two requests in step 26 become a repeatable check. The intruder
  must be refused, and the ledger client must get `ledger-ok`. A change that
  reopens the path fails the check before it reaches a cluster that matters.

The entry closes when the template is in use for every team namespace and the
step 26 check passes on each one.

## Hands-on: a guardrail, then a gate

This lab does the work the rest of the chapter describes. You write one
policy, first as a warning that records results and then as a refusal. Part 1
runs the policy in the Kyverno CLI as a pull request check and needs no
cluster. Part 2 installs Kyverno on a kind cluster that you own and rolls the
policy out from a guardrail to a gate. Part 3 shows who may override the gate
and runs an exception from request to revoke. Part 4 shows a pod that both
admission layers passed, and the NetworkPolicy that stops it.

### Lab header

- **Tier A.** A one-node kind v0.33.0 cluster on Kubernetes v1.37.0. The node
  image is pinned by digest, and Pod Security `restricted` is the cluster
  default. kubectl v1.37.2 and Helm v3.22.1 run against it.
- **Versions.** Kyverno chart 3.10.0 (app v1.20.0) and Kyverno CLI v1.20.0.
  The chart and the CLI are checked against their published SHA-256 values,
  and every Kyverno image is pinned by digest. The workloads use
  `busybox:1.36` pinned by digest; the digest is in the manifests below.
- **Where it ran.** The recorded run is on a GitHub Actions runner with 4 vCPU,
  about 16 GiB of memory and Ubuntu 26.04.1, not on the lab host. The job took
  4 min 20 s:
  [run 48638267592](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48638267592).
  It was the third of three runs, and the first two are described below.
- **Script and transcript.** The script is
  `full-guide/examples/security-lab/labs/18-02.sh`. The transcript it
  produced is `full-guide/examples/security-lab/evidence/18-02.txt`. Every
  output block below is copied from that transcript, and each command is one
  the transcript's `$` lines show, except step 4, which the script runs
  without echoing it. The setup the script runs without echoing it
  (variables, helper functions, the files it writes) is shown where it is
  first needed.
- **Run only against clusters you own.** Part 1 touches no cluster. Parts 2 to
  4 create namespaces, a Helm release and cluster-scoped objects, so point
  `kubectl` and `helm` only at a kind cluster you created for this. The script
  refuses a `kubectl` context that does not start with `kind-`, and it refuses
  to start if Kyverno, or any CRD from the `wgpolicyk8s.io` or `openreports`
  policy-report groups, is already on the cluster. The cleanup deletes those
  CRDs, so the script only removes what it installed.
- **Cleanup.** On exit the script deletes the four `p18-02-*` namespaces, the
  Kyverno Helm release, its webhook configurations, its CRDs and its cluster
  roles. Step 28 of the transcript counts what is left: `namespaces: 0`,
  `kyverno CRDs: 0`, `kyverno webhooks: 0` and `kyverno cluster roles: 0`.
- **What did not work the first time.** Four things, all fixed in the script
  that the transcript records.
  1. [Chapter 05.07](../05-security/07-admission-control-and-policy-as-code.md)
     pins chart 3.9.2 and a `ClusterPolicy`. Kyverno 1.20 no longer runs that
     kind, and the 3.10.0 chart refuses to install while one exists. This lab
     uses `ValidatingPolicy` instead. The step 8 notes say why.
  2. The CLI evaluated zero resources while the policy carried a
     `namespaceSelector`, because the CLI has no namespace labels. The pull
     request copy drops those lines. Step 2 explains.
  3. The first runner run used `kubectl auth can-i patch namespace NAME`. The
     right form is `namespace/NAME`. The denied exception also printed a page
     of `last-applied-configuration`, so the revoke step now uses a one-field
     patch.
  4. In the second runner run, a label column whose dots the shell had
     unescaped printed `<none>`. The column was dropped from the output.

### Part 1: the policy, and the CLI as a pull request check (steps 1 to 3)

Part 1 needs no cluster. It checks the Kyverno CLI, then runs one policy over
two manifests the way a pull request would. Save the policy below as
`policy.yaml`. Part 2 applies it to the cluster.

```yaml
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: require-image-digest
  annotations:
    policies.kyverno.io/title: Require an image digest
    policies.kyverno.io/description: Every container image names a digest, so a tag cannot be repointed after review.
spec:
  evaluation:
    mode: Kubernetes
  # The guardrail: tell the client, and record the result in a policy report.
  # Nothing is refused.
  validationActions: [Warn, Audit]
  matchConstraints:
    # Only the lab's team namespaces. A policy that reaches every namespace
    # would also judge the cluster's own Pods.
    namespaceSelector:
      matchLabels:
        security.example/guardrail: p18-02
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  validations:
    - expression: "object.spec.containers.all(c, c.image.matches('@sha256:[a-f0-9]{64}$'))"
      message: "every container image must be pinned by digest (name@sha256:...)"
```

Several fields in the policy are new to this chapter. Here is what each one
does, the first time it appears.

- **`apiVersion` and `kind`.** `ValidatingPolicy` in `policies.kyverno.io/v1`
  is the CEL-based policy type. Kyverno marks it stable in v1.20.0. The
  `ClusterPolicy` kind it replaces is deprecated as of v1.19 and removed in
  v1.20. See the
  [migration guide](https://kyverno.io/docs/guides/migration-to-cel/).
- **`spec.evaluation.mode: Kubernetes`.** Sets what the policy is evaluated
  against. The CRD allows `Kubernetes`, `HTTP` or `Envoy`, and defaults to
  `Kubernetes`, which is the mode for objects that the API server admits. The
  same CRD says `evaluation.background.enabled` defaults to true, so the policy
  is also evaluated against objects that already exist. That is how step 11
  finds a workload that predates the policy. See the
  [ValidatingPolicy reference](https://kyverno.io/docs/policy-types/validating-policy/).
- **`spec.validationActions`.** What the policy does on a match. `Warn` sends a
  warning back to the client in the HTTP `Warning` header. `Audit` records the
  result in a policy report. `Deny` refuses the request. `Deny` and `Warn`
  cannot be listed together, so the gate in step 13 changes the list to
  `[Deny, Audit]` rather than adding `Deny` to `Warn`.
- **`matchConstraints.namespaceSelector`.** The policy judges only namespaces
  that carry the label `security.example/guardrail: p18-02`. The comment in the
  file gives the reason: without it, the policy would also judge the cluster's
  own Pods.
- **`matchConstraints.resourceRules`.** The rule applies to Pods on `CREATE`
  and `UPDATE`.
- **`validations[].expression`.** A CEL expression over the object being
  admitted. `object.spec.containers` is the list of containers. `all(c, ...)`
  is true only when every container passes. `matches('@sha256:[a-f0-9]{64}$')`
  requires the image to end in a SHA-256 digest. An image written as
  `busybox:1.36` fails it, and the `message` is what the client sees. The
  expression covers `spec.containers` only. An image in `initContainers` or
  `ephemeralContainers` is not judged, so a production policy must cover those
  lists too.
- **Autogen.** The rule above names Pods, but Kyverno also generates the
  pod-controller rules by default (`autogen.podControllers.enabled` defaults to
  true, for all supported controllers), so the same expression judges
  Deployments. The reports the lab reads in step 11 list Deployments for that
  reason.

The team's workloads are a ledger, the Service in front of it and a client that
calls it. They run under the baseline: a dedicated ServiceAccount that does not
mount a token, a read-only root filesystem with `/tmp` as an `emptyDir`, and no
capabilities. The [baseline](../01-core-workloads/01-pods.md#baseline) explains
each field. Save this as `team-a.yaml`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: workload
  namespace: p18-02-team-a
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger
  namespace: p18-02-team-a
  labels:
    app.kubernetes.io/name: ledger
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: ledger
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ledger
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
          command: ["sh", "-c", "echo ledger-ok > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
          ports:
            - containerPort: 8080
              name: http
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
kind: Service
metadata:
  name: ledger
  namespace: p18-02-team-a
spec:
  selector:
    app.kubernetes.io/name: ledger
  ports:
    - name: http
      port: 8080
      targetPort: http
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger-client
  namespace: p18-02-team-a
  labels:
    app.kubernetes.io/name: ledger-client
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: ledger-client
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ledger-client
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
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
```

Every command below reads a few shell variables and one helper. Set them in
the shell you run the lab from. The versions and digests are the ones the
script pins. `CHART_SHA256` is the digest the chart repository's `index.yaml`
lists for chart 3.10.0, `CHECKSUMS_SHA256` is the digest GitHub shows for the
release's `checksums.txt`, and each `D_` value is the registry digest of a
Kyverno image at tag `v1.20.0`. `ASSET` is the CLI build for your machine, and
the recorded run used the Linux x86-64 build. `verify` prints `OK` when a
file's SHA-256 matches and stops with an error when it does not.

```bash
KYVERNO=v1.20.0
CHART=3.10.0
CHART_SHA256=55961392dc0821eb367323f0e9585c061dd4407ef7ada921bd56ea1642c2a301
CHECKSUMS_SHA256=b33755669f3337ff7d172f45382b55f0a96f39c87cf66c7f18274ef5cc414292
D_KYVERNO=sha256:9de49c5416ea536f00a205527197ac048abdf32c5a75d633cd9afff8928f359d
D_KYVERNOPRE=sha256:339067e083430e0c97007541bef9cfdbac89bee13f7228772c77ae8aead14b8b
D_REPORTS=sha256:f54e3cc106fadb1a615d0ec11c42f741f51d3580a5f70dfbe7bd7ec58864ef03
D_CLI=sha256:bd2b8b7c9d550ecf04e0bacaf351adce2f82ce67fd3f291075edcee7f8ab4ab4
D_READINESS=sha256:6079a30d75fe7ba868a5a7e5dfa71ee92a3a8bae97adcea1c8cfb1009280ee6c
POLICY=require-image-digest
VPOL=validatingpolicies.policies.kyverno.io
POLEX=policyexceptions.policies.kyverno.io
DEPLOYER=system:serviceaccount:p18-02-team-b:team-deployer
APPROVER=system:serviceaccount:p18-02-exceptions:approver

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  ASSET=kyverno-cli_${KYVERNO}_linux_x86_64.tar.gz ;;
  Linux-aarch64) ASSET=kyverno-cli_${KYVERNO}_linux_arm64.tar.gz ;;
  Darwin-arm64)  ASSET=kyverno-cli_${KYVERNO}_darwin_arm64.tar.gz ;;
  Darwin-x86_64) ASSET=kyverno-cli_${KYVERNO}_darwin_x86_64.tar.gz ;;
esac

verify() {
  local got
  got=$( (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1)
  if [ "$got" = "$2" ]; then echo "$1: OK"; else echo "$1: SHA-256 MISMATCH, expected $2 got $got" >&2; return 2; fi
}
```

Step 1 downloads the CLI and its `checksums.txt` from the
[v1.20.0 release](https://github.com/kyverno/kyverno/releases/tag/v1.20.0) and
checks both against the published SHA-256. The recorded output names the Linux
x86-64 tarball, so yours names the build for your machine.

```bash
base=https://github.com/kyverno/kyverno/releases/download/$KYVERNO
curl -fsSL -o checksums.txt "$base/checksums.txt" && curl -fsSL -o "$ASSET" "$base/$ASSET"
verify checksums.txt "$CHECKSUMS_SHA256" &&
verify "$ASSET" "$(awk -v a="$ASSET" '$2 == a {print $1}' checksums.txt)"
```

<!-- gate: output -->
```text
checksums.txt: OK
kyverno-cli_v1.20.0_linux_x86_64.tar.gz: OK
```

```bash
mkdir -p bin && tar -xzf "$ASSET" -C bin kyverno && export PATH="$PWD/bin:$PATH"
kyverno version | head -1
```

<!-- gate: output -->
```text
Version: v1.20.0
```

Step 2 runs the policy over `team-a.yaml` the way the pull request check does.
The check runs `policy-ci.yaml`, a copy of `policy.yaml` with three lines
removed: `namespaceSelector:`, `matchLabels:` and the
`security.example/guardrail` label line under it. The CLI has no namespace
labels, so with the selector in place it matched nothing and reported zero
resources. Without it, the CLI evaluates the rule. The two Deployments in
`team-a.yaml` are the two passes, because autogen turns the Pod rule into a rule
for each Deployment. The selector stays in `policy.yaml`, the file Part 2
applies to the cluster.

```bash
grep -v -E 'namespaceSelector:|matchLabels:|security.example/guardrail' policy.yaml > policy-ci.yaml
kyverno apply policy-ci.yaml --resource team-a.yaml; echo "exit=$?"
```

<!-- gate: output -->
```text
Applying 1 policy rule(s) to 4 resource(s)...

pass: 2, fail: 0, warn: 0, error: 0, skip: 0 
exit=0
```

Step 3 is a deliberate failure. `legacy-batch.yaml` names its image by tag, so
the CLI reports a failure and exits 1. The exit code is what makes the check a
gate. Whether a failing exit code blocks a merge is up to the CI job that runs
the CLI.

`legacy-batch` is the one workload in this chapter that the policy is built to
refuse. It names its image by tag, and that is its only departure from the
baseline. It runs only in the lab's own namespace, `p18-02-team-b`, which Part 2
creates at `restricted`. The chapter does not carry the insecure-on-purpose
marker on it, because the marker is for a block that the static scanner's five
core checks reject, and a tag-pinned image passes all five. The policy, not the
scanner, is what refuses it. Save it without the two comment lines, so that the
line numbers match the diff in step 12.

```yaml
# DELIBERATELY TAG-PINNED: the policy refuses this image reference. It carries
# the rest of the baseline. Lab cluster only.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: legacy-batch
  namespace: p18-02-team-b
  labels:
    app.kubernetes.io/name: legacy-batch
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: legacy-batch
  template:
    metadata:
      labels:
        app.kubernetes.io/name: legacy-batch
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox:1.36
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
```


```bash
kyverno apply policy-ci.yaml --resource legacy-batch.yaml; echo "exit=$?"
```

<!-- gate: output -->
```text
Applying 1 policy rule(s) to 1 resource(s)...
policy require-image-digest -> resource p18-02-team-b/Deployment/legacy-batch failed:
1 - validation every container image must be pinned by digest (name@sha256:...)

pass: 0, fail: 1, warn: 0, error: 0, skip: 0 
exit=1
```

### Part 2: the guardrail, then the gate (steps 4 to 15)

Part 2 runs on a kind cluster you own. It has the guardrail first, with the
policy warning and recording but refusing nothing, and then the gate, which
refuses. Kyverno is installed from its chart, checked against the chart's
published digest, with every image pinned by digest.

Step 4 checks that no `p18-02-*` namespace is left from an earlier run. The
script deletes any that are, waits for them to go, and prints `none left`. The
check that Kyverno is not already installed runs before it. The script runs
this step without echoing it, so the transcript has no `$` line for it and the
output below comes from the script's own `echo`, not from `kubectl`. The delete
prints nothing. Pasted on its own, the first command shows no output; the
loop and the `echo` are what print `none left`.

```bash
kubectl delete ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b --ignore-not-found --wait=false
until [ "$(kubectl get ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b --ignore-not-found --no-headers | wc -l)" -eq 0 ]; do sleep 5; done
echo 'none left'
```

<!-- gate: output -->
```text
none left
```

Step 5 creates four namespaces. Each one is at `restricted` for `enforce`,
`audit` and `warn`, with the same version, `v1.37`. The Kyverno and exception
namespaces are not in scope for the policy, so they carry no guardrail label.
The two team namespaces carry `security.example/guardrail: p18-02`, which the
policy selects. Save this as `namespaces.yaml`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-02-kyverno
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
  name: p18-02-exceptions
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
  name: p18-02-team-a
  labels:
    security.example/guardrail: p18-02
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
  name: p18-02-team-b
  labels:
    security.example/guardrail: p18-02
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

```bash
kubectl apply -f namespaces.yaml
```

<!-- gate: output -->
```text
namespace/p18-02-kyverno created
namespace/p18-02-exceptions created
namespace/p18-02-team-a created
namespace/p18-02-team-b created
```

```bash
kubectl get ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b -L pod-security.kubernetes.io/enforce -L security.example/guardrail
```

<!-- gate: output -->
```text
NAME                STATUS   AGE   ENFORCE      GUARDRAIL
p18-02-kyverno      Active   0s    restricted   
p18-02-exceptions   Active   0s    restricted   
p18-02-team-a       Active   0s    restricted   p18-02
p18-02-team-b       Active   0s    restricted   p18-02
```

Step 6 creates two identities, each in one namespace. The team deployer may
change Deployments in `p18-02-team-b` and nothing else. The approver may manage
PolicyExceptions in `p18-02-exceptions` and nothing else. Save this as
`rbac.yaml`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: team-deployer
  namespace: p18-02-team-b
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: deploy
  namespace: p18-02-team-b
rules:
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: deploy
  namespace: p18-02-team-b
subjects:
  - kind: ServiceAccount
    name: team-deployer
    namespace: p18-02-team-b
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: deploy
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: approver
  namespace: p18-02-exceptions
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: approve-exceptions
  namespace: p18-02-exceptions
rules:
  - apiGroups: ["policies.kyverno.io"]
    resources: ["policyexceptions"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: approve-exceptions
  namespace: p18-02-exceptions
subjects:
  - kind: ServiceAccount
    name: approver
    namespace: p18-02-exceptions
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: approve-exceptions
```

```bash
kubectl apply -f rbac.yaml
```

<!-- gate: output -->
```text
serviceaccount/team-deployer created
role.rbac.authorization.k8s.io/deploy created
rolebinding.rbac.authorization.k8s.io/deploy created
serviceaccount/approver created
role.rbac.authorization.k8s.io/approve-exceptions created
rolebinding.rbac.authorization.k8s.io/approve-exceptions created
```

Step 7 applies the workloads before any policy exists. Save the intruder as
`team-b.yaml`. It is a Deployment whose Pod only sleeps, with a digest-pinned
image, and it plays the compromised workload in Part 4. `legacy-batch.yaml` is
the file from Part 1, and it is applied as the team deployer, so the deployer's
role is what lets it in.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: workload
  namespace: p18-02-team-b
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: intruder
  namespace: p18-02-team-b
  labels:
    app.kubernetes.io/name: intruder
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: intruder
  template:
    metadata:
      labels:
        app.kubernetes.io/name: intruder
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox:1.36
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
```

```bash
kubectl apply -f team-a.yaml
```

<!-- gate: output -->
```text
serviceaccount/workload created
deployment.apps/ledger created
service/ledger created
deployment.apps/ledger-client created
```

```bash
kubectl apply -f team-b.yaml
```

<!-- gate: output -->
```text
serviceaccount/workload created
deployment.apps/intruder created
```

```bash
kubectl --as="$DEPLOYER" apply -f legacy-batch.yaml
```

<!-- gate: output -->
```text
deployment.apps/legacy-batch created
```

The last command lists the four workloads. `legacy-batch` runs by tag and the
other three by digest.

```bash
kubectl get deploy -A -l 'app.kubernetes.io/name in (ledger,ledger-client,intruder,legacy-batch)' -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image
```

<!-- gate: output -->
```text
NAMESPACE       NAME            READY   IMAGE
p18-02-team-a   ledger          1       busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
p18-02-team-a   ledger-client   1       busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
p18-02-team-b   intruder        1       busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
p18-02-team-b   legacy-batch    1       busybox:1.36
```

Step 8 installs Kyverno. First the chart is downloaded and checked against the
digest the chart repository's index lists for version 3.10.0. The `grep -c`
line confirms the index has that digest, and `verify` checks the file. Then
Helm installs it with every image pinned. The chart builds each image as
`repository:tag`, so the tag value `v1.20.0@sha256:...` renders a tag and a
digest together. The five `D_` variables set earlier are those digests, and the
[chart's `values.yaml`](https://kyverno.github.io/kyverno/kyverno-3.10.0.tgz)
has the seven image keys. The install also turns off the background and cleanup
controllers, and it enables PolicyExceptions for one namespace, which Part 3
uses. Turning the background controller off does not stop the policy report
from covering objects that already exist, as step 11 shows.

Why this lab does not pin chart 3.9.2 as [chapter
05.07](../05-security/07-admission-control-and-policy-as-code.md) does: 3.9.2
is app v1.19.2, which still runs `ClusterPolicy`. Kyverno 1.20 no longer
executes that kind, and the 3.10.0 chart blocks an install while legacy
policies exist, unless you set an acknowledgement value. The lab therefore
uses 3.10.0 and `ValidatingPolicy`, which the migration guide describes as
having full feature parity since v1.19. The cleanup controller is off because
the lab does not use a TTL to expire an exception. Part 3 checks the expiry
with a script instead.

```bash
curl -fsSL -o kyverno-$CHART.tgz https://kyverno.github.io/kyverno/kyverno-$CHART.tgz
echo "the repository index lists this digest: $(curl -fsSL https://kyverno.github.io/kyverno/index.yaml | grep -c "digest: $CHART_SHA256")"
verify kyverno-$CHART.tgz "$CHART_SHA256"
```

<!-- gate: output -->
```text
the repository index lists this digest: 1
kyverno-3.10.0.tgz: OK
```

```bash
helm upgrade --install kyverno ./kyverno-$CHART.tgz --namespace p18-02-kyverno --wait --timeout 8m \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set backgroundController.enabled=false --set cleanupController.enabled=false \
  --set features.policyExceptions.enabled=true --set features.policyExceptions.namespace=p18-02-exceptions \
  --set admissionController.container.image.tag=$KYVERNO@$D_KYVERNO \
  --set admissionController.initContainer.image.tag=$KYVERNO@$D_KYVERNOPRE \
  --set reportsController.image.tag=$KYVERNO@$D_REPORTS \
  --set upgrade.legacyPolicyCheck.image.tag=$KYVERNO@$D_CLI \
  --set crds.migration.image.tag=$KYVERNO@$D_CLI \
  --set webhooksCleanup.image.tag=$KYVERNO@$D_READINESS \
  --set test.image.tag=$KYVERNO@$D_READINESS 2>&1 | grep -E '^(NAME|STATUS|Error)'
```

<!-- gate: output -->
```text
NAME: kyverno
NAMESPACE: p18-02-kyverno
STATUS: deployed
```

```bash
helm list -n p18-02-kyverno -o json | jq -r '.[] | .name + " " + .chart + " " + .app_version + " " + .status'
```

<!-- gate: output -->
```text
kyverno kyverno-3.10.0 v1.20.0 deployed
```

```bash
kubectl -n p18-02-kyverno get deploy
```

<!-- gate: output -->
```text
NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
kyverno-admission-controller   1/1     1            1           19s
kyverno-reports-controller     1/1     1            1           19s
```

```bash
kubectl -n p18-02-kyverno get pods -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../' | sort -u
```

<!-- gate: output -->
```text
reg.kyverno.io/kyverno/kyverno:v1.20.0@sha256:9de49c5416ea...
reg.kyverno.io/kyverno/reports-controller:v1.20.0@sha256:f54e3cc106fa...
```

Step 9 applies the policy with `[Warn, Audit]`. `VPOL` and `POLICY`, set
earlier, hold the resource name `validatingpolicies.policies.kyverno.io` and
`require-image-digest`.

```bash
kubectl apply -f policy.yaml
```

<!-- gate: output -->
```text
validatingpolicy.policies.kyverno.io/require-image-digest created
```

```bash
kubectl get "$VPOL" "$POLICY" -o jsonpath='{.spec.validationActions}{"\n"}'
```

<!-- gate: output -->
```text
["Warn","Audit"]
```

Step 10 applies a new Deployment with a tag. The script builds
`report-export.yaml` from `legacy-batch.yaml` by renaming the Deployment. The
`Warn` action sends the `Warning:` line back to the client, and the Deployment
is still created.

A new policy takes a few seconds to reach the webhook. The script polls
between the two commands below without echoing the loop, and if you run them by
hand you should wait too. Otherwise the apply may print no `Warning:` line.

```bash
sed 's/legacy-batch/report-export/g' legacy-batch.yaml > report-export.yaml
until kubectl --as="$DEPLOYER" apply --dry-run=server -f report-export.yaml 2>&1 | grep -qi warning; do sleep 2; done
kubectl --as="$DEPLOYER" apply -f report-export.yaml
```

<!-- gate: output -->
```text
Warning: Policy require-image-digest failed: every container image must be pinned by digest (name@sha256:...)
deployment.apps/report-export created
```

Step 11 reads the policy reports. Kyverno records the `Audit` results in
PolicyReport objects. The `reports` helper below lists the PolicyReport for each
Deployment in a `p18-02-*` namespace and prints the result of
`require-image-digest`. It selects Deployments only, so every row is a
Deployment. `legacy-batch` was running before the policy existed, and the
report has a `fail` for it anyway, because the policy is also evaluated against
objects that already exist. That is drift: a finding in a workload that was
admitted before the rule. It is the finding that the shift-right loop sends back
to Plan.

```bash
reports() {
  kubectl get policyreports.wgpolicyk8s.io -A -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.namespace | startswith("p18-02-"))
    | select(.scope.kind == "Deployment")
    | .metadata.namespace + "/" + .scope.name + " " + ([.results[] | select(.policy == "require-image-digest") | .result] | unique | join(","))' | sort
}
reports
```

<!-- gate: output -->
```text
p18-02-team-a/ledger pass
p18-02-team-a/ledger-client pass
p18-02-team-b/intruder pass
p18-02-team-b/legacy-batch fail
p18-02-team-b/report-export fail
```

Step 12 fixes `legacy-batch`. The change is one line, from the tag to the
digest. The `sed` command below writes the fixed copy, and `diff` shows the one
line that changed. Apply the fixed file, delete `report-export`, then read the
reports again. The script waits for the reports to settle before it reads them,
so run `reports` again if a `fail` row is still there a few seconds after the
delete.

```bash
sed "s#image: busybox:1.36#image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662#" legacy-batch.yaml > legacy-batch-fixed.yaml
diff legacy-batch.yaml legacy-batch-fixed.yaml
```

<!-- gate: output -->
```text
28c28
<           image: busybox:1.36
---
>           image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

```bash
kubectl --as="$DEPLOYER" apply -f legacy-batch-fixed.yaml
```

<!-- gate: output -->
```text
deployment.apps/legacy-batch configured
```

```bash
kubectl --as="$DEPLOYER" delete -f report-export.yaml
```

<!-- gate: output -->
```text
deployment.apps "report-export" deleted from p18-02-team-b namespace
```

```bash
reports
```

<!-- gate: output -->
```text
p18-02-team-a/ledger pass
p18-02-team-a/ledger-client pass
p18-02-team-b/intruder pass
p18-02-team-b/legacy-batch pass
```

Step 13 is the gate. The patch changes the policy from `[Warn, Audit]` to
`[Deny, Audit]`. `Audit` stays, so the reports keep recording results. The
patch also takes a few seconds to reach the webhook, so step 14 starts with a
wait.

```bash
kubectl patch "$VPOL" "$POLICY" --type merge -p '{"spec":{"validationActions":["Deny","Audit"]}}'
```

<!-- gate: output -->
```text
validatingpolicy.policies.kyverno.io/require-image-digest patched
```

Step 14 is a deliberate refusal. Wait until the webhook denies the request:

```bash
until kubectl --as="$DEPLOYER" apply --dry-run=server -f report-export.yaml 2>&1 | grep -q denied; do sleep 2; done
```

The same tag-pinned Deployment is now denied
at admission, and the error names the webhook and the policy. The second command
shows that the refused Deployment was never created.

```bash
kubectl --as="$DEPLOYER" apply -f report-export.yaml
```

<!-- gate: output -->
```text
Error from server: error when creating "report-export.yaml": admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy require-image-digest failed: every container image must be pinned by digest (name@sha256:...)
```

```bash
kubectl -n p18-02-team-b get deploy -o name
```

<!-- gate: output -->
```text
deployment.apps/intruder
deployment.apps/legacy-batch
```

Step 15 applies the fixed `legacy-batch` again. It is the file step 12 applied,
so `kubectl` reports `unchanged`. Its image is a digest, so the gate admits it.

```bash
kubectl --as="$DEPLOYER" apply -f legacy-batch-fixed.yaml
```

<!-- gate: output -->
```text
deployment.apps/legacy-batch unchanged
```

### Part 3: who may override the gate (steps 16 to 23)

Part 3 asks who may do what, runs one exception from request to revoke, and
shows what the engine does and does not read. It uses the two identities from
step 6.

Step 16 asks seven questions, each as a named identity, with
`kubectl auth can-i`. The `can` helper prints the question and the answer on one
line. Note the form `namespace/p18-02-team-b` for the namespace question: a
bare `namespace p18-02-team-b` is the wrong form.

```bash
can() { printf '%-50s %s\n' "$1" "$(kubectl auth can-i "${@:2}" 2>/dev/null)"; }
can "team deployer: create deployments in team-b" create deployments -n p18-02-team-b --as="$DEPLOYER"
can "team deployer: patch the policy" patch "$VPOL" --as="$DEPLOYER"
can "team deployer: relabel its namespace" patch namespace/p18-02-team-b --as="$DEPLOYER"
can "team deployer: create an exception" create "$POLEX" -n p18-02-exceptions --as="$DEPLOYER"
can "platform approver: create an exception" create "$POLEX" -n p18-02-exceptions --as="$APPROVER"
can "platform approver: patch the policy" patch "$VPOL" --as="$APPROVER"
can "platform approver: create deployments in team-b" create deployments -n p18-02-team-b --as="$APPROVER"
```

<!-- gate: output -->
```text
team deployer: create deployments in team-b        yes
team deployer: patch the policy                    no
team deployer: relabel its namespace               no
team deployer: create an exception                 no
platform approver: create an exception             yes
platform approver: patch the policy                no
platform approver: create deployments in team-b    no
```

Read the result as a split of duties. The team deployer ships workloads in its
own namespace and nothing more. The platform approver grants exceptions and
does not ship team workloads. Neither identity changes the policy.

Step 17 is a team asking for an exception. The team has a vendor job that is
published only by tag. The script builds `batch-import.yaml` from
`legacy-batch.yaml` by renaming the Deployment, and the policy refuses it. The
deployer then tries to grant itself the exception and is forbidden. The
exception is a PolicyException in the exceptions namespace. It carries the
reason, the owner, the approver and the expiry as annotations, and it matches
one namespace and one workload name. The expiry is 30 days out. Save it as
`exception.yaml`:

```bash
sed 's/legacy-batch/batch-import/g' legacy-batch.yaml > batch-import.yaml
exp=$(date -u -d '+30 days' +%F 2>/dev/null || date -u -v+30d +%F)
cat >exception.yaml <<YAML
apiVersion: policies.kyverno.io/v1
kind: PolicyException
metadata:
  name: batch-import
  namespace: p18-02-exceptions
  annotations:
    security.example/exception-reason: "Vendor job image is only published by tag. Digest requested from the vendor."
    security.example/exception-owner: "team-b"
    security.example/exception-approver: "platform-security"
    security.example/exception-expires: "$exp"
spec:
  policyRefs:
    - name: require-image-digest
      kind: ValidatingPolicy
  matchConditions:
    - name: batch-import-in-team-b
      expression: "object.metadata.namespace == 'p18-02-team-b' && object.metadata.name.matches('^batch-import(-[a-z0-9]+)*$')"
YAML
```

```bash
kubectl --as="$DEPLOYER" apply -f batch-import.yaml
```

<!-- gate: output -->
```text
Error from server: error when creating "batch-import.yaml": admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy require-image-digest failed: every container image must be pinned by digest (name@sha256:...)
```

```bash
kubectl --as="$DEPLOYER" create -f exception.yaml
```

<!-- gate: output -->
```text
Error from server (Forbidden): error when creating "exception.yaml": policyexceptions.policies.kyverno.io is forbidden: User "system:serviceaccount:p18-02-team-b:team-deployer" cannot create resource "policyexceptions" in API group "policies.kyverno.io" in the namespace "p18-02-exceptions"
```

Step 18 is the grant. The platform approver creates the exception. The same
Deployment is then applied by the deployer, and this time the policy lets it
through. The script waits a few seconds for Kyverno to load the exception
before this step.

```bash
kubectl --as="$APPROVER" apply -f exception.yaml
```

<!-- gate: output -->
```text
policyexception.policies.kyverno.io/batch-import created
```

```bash
kubectl --as="$DEPLOYER" apply -f batch-import.yaml
```

<!-- gate: output -->
```text
deployment.apps/batch-import created
```

```bash
kubectl -n p18-02-team-b get deploy batch-import legacy-batch
```

<!-- gate: output -->
```text
NAME           READY   UP-TO-DATE   AVAILABLE   AGE
batch-import   1/1     1            1           0s
legacy-batch   1/1     1            1           83s
```

Step 19 reads the report. The exempted workload is a `skip`, and a second
tag-pinned workload from the same team is still refused, so the exception
covers only the one workload it names.

```bash
reports
```

<!-- gate: output -->
```text
p18-02-team-a/ledger pass
p18-02-team-a/ledger-client pass
p18-02-team-b/batch-import skip
p18-02-team-b/intruder pass
p18-02-team-b/legacy-batch pass
```

```bash
kubectl --as="$DEPLOYER" apply -f report-export.yaml
```

<!-- gate: output -->
```text
Error from server: error when creating "report-export.yaml": admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy require-image-digest failed: every container image must be pinned by digest (name@sha256:...)
```

Step 20 is the check that reads the dates. Kyverno never reads
`exception-expires`, so a script has to. The script lists each exception whose
recorded date is before today, and it exits 1 when it finds one. Run it now,
while the date is 30 days out, and it exits 0. A real expiry date cannot be
waited for inside a lab, so the second command moves the annotation back to
yesterday and runs the check again.

```bash
cat >expiry-check.sh <<'SH'
#!/usr/bin/env bash
today=$(date -u +%F)
kubectl -n p18-02-exceptions get policyexceptions.policies.kyverno.io -o json | jq -r --arg today "$today" '
  .items[] | select(.metadata.annotations["security.example/exception-expires"] < $today)
  | "lapsed: " + .metadata.name + " expired " + .metadata.annotations["security.example/exception-expires"]
    + ", owner " + .metadata.annotations["security.example/exception-owner"]' | tee lapsed.txt
[ ! -s lapsed.txt ]
SH
bash expiry-check.sh; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

```bash
past=$(date -u -d '-1 day' +%F 2>/dev/null || date -u -v-1d +%F)
kubectl --as="$APPROVER" -n p18-02-exceptions annotate "$POLEX" batch-import --overwrite security.example/exception-expires="$past"
bash expiry-check.sh; echo "exit=$?"
```

<!-- gate: output -->
```text
policyexception.policies.kyverno.io/batch-import annotated
lapsed: batch-import expired 2026-12-09, owner team-b
exit=1
```

The recorded date, `2026-12-09`, is the day before the run. Yours is the day
before yours.

Step 21 shows that the engine does not read the date. The deployer applies a
new version of the Deployment, one that changes only the `sleep` argument, with
the lapsed date still on the exception. The engine admits it.

```bash
sed 's/sleep", "3600"/sleep", "3601"/' batch-import.yaml > batch-import-v2.yaml
kubectl --as="$DEPLOYER" apply -f batch-import-v2.yaml
```

<!-- gate: output -->
```text
deployment.apps/batch-import configured
```

Step 22 is the revoke. The approver deletes the exception, and the deployer's
next write is judged against the policy again. The write is a patch of one
field, `replicas`, and it is refused with the image rule's message. The gate
judges the whole object on every write. The revoke also takes a few seconds to
reach the webhook, and the script waits for it. By hand, run the loop below
after the delete and before the patch, or the patch may go through:

```bash
until kubectl --as="$DEPLOYER" -n p18-02-team-b patch deploy batch-import --dry-run=server --type merge -p '{"spec":{"replicas":2}}' 2>&1 | grep -q denied; do sleep 2; done
```

```bash
kubectl --as="$APPROVER" -n p18-02-exceptions delete "$POLEX" batch-import
```

<!-- gate: output -->
```text
policyexception.policies.kyverno.io "batch-import" deleted from p18-02-exceptions namespace
```

```bash
kubectl --as="$DEPLOYER" -n p18-02-team-b patch deploy batch-import --type merge -p '{"spec":{"replicas":2}}'
```

<!-- gate: output -->
```text
Error from server: admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy require-image-digest failed: every container image must be pinned by digest (name@sha256:...)
```

Step 23 reads the Deployment after the revoke. The workload is still ready,
and the command shows the `sleep 3601` from step 21. A revoke stops new
admissions. It does not touch what is already running.

```bash
kubectl -n p18-02-team-b get deploy batch-import -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,COMMAND:.spec.template.spec.containers[0].command
```

<!-- gate: output -->
```text
NAME           READY   COMMAND
batch-import   1       [sleep 3601]
```

### Part 4: defence in depth on one threat (steps 24 to 26)

Part 4 is the threat from the defence-in-depth section. The intruder from
step 7 is a Pod in `p18-02-team-b` that passed Pod Security and the Kyverno
gate. The ledger in `p18-02-team-a` serves the single line `ledger-ok`. The
`req` helper sends one request from a Deployment's Pod to the ledger with a
three-second timeout. Save the two policies as `netpol.yaml`. The first
selects every Pod in `p18-02-team-a` for ingress and allows none. The second
opens one path, from the ledger client to the ledger on port 8080.

```bash
req() {
  kubectl -n "$1" exec "deploy/$2" -- wget -q -T 3 -O- http://ledger.p18-02-team-a.svc.cluster.local:8080/
}
```

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-02-team-a
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger-from-its-client
  namespace: p18-02-team-a
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: ledger
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: ledger-client
      ports:
        - protocol: TCP
          port: 8080
```

Step 24 is a deliberate failure. No NetworkPolicy exists yet. The namespace is
at `restricted`, the intruder is `Running` with a digest-pinned image, and the
policy report says `pass`. The request from the intruder still reaches the
ledger.

```bash
kubectl get ns p18-02-team-b -L pod-security.kubernetes.io/enforce
kubectl -n p18-02-team-b get pods -l app.kubernetes.io/name=intruder -o custom-columns=PHASE:.status.phase,IMAGE:.spec.containers[0].image
reports | grep intruder
```

<!-- gate: output -->
```text
NAME            STATUS   AGE    ENFORCE
p18-02-team-b   Active   2m6s   restricted
PHASE     IMAGE
Running   busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
p18-02-team-b/intruder pass
```

```bash
req p18-02-team-b intruder
```

<!-- gate: output -->
```text
ledger-ok
```

Step 25 adds the missing layer.

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/ledger-from-its-client created
```

Step 26 sends the same request from the intruder, and then one from the
ledger client. The intruder times out and `kubectl exec` passes on the exit
code of `wget`. The client still gets its answer. The script waits until the
intruder's request fails before it records this step, because the CNI takes a
moment to program the new rules.

```bash
req p18-02-team-b intruder; echo "exit=$?"
```

<!-- gate: output -->
```text
wget: download timed out
command terminated with exit code 1
exit=1
```

```bash
req p18-02-team-a ledger-client; echo "exit=$?"
```

<!-- gate: output -->
```text
ledger-ok
exit=0
```

### Clean up (steps 27 and 28)

Step 27 deletes what the lab created: the policy, the Helm release, the
webhook configurations, the four namespaces, then the CRDs and cluster roles.
The chart keeps its CRDs and a ConfigMap when it is uninstalled, as the output
shows, so the script removes the leftovers itself. It discards the output of
the three commands that follow the uninstall, and the recorded transcript shows
only the namespace deletion.

```bash
kubectl delete "$VPOL" "$POLICY" --ignore-not-found
```

<!-- gate: output -->
```text
validatingpolicy.policies.kyverno.io "require-image-digest" deleted
```

```bash
helm uninstall kyverno --namespace p18-02-kyverno --no-hooks
```

<!-- gate: output -->
```text
These resources were kept due to the resource policy:
[CustomResourceDefinition] cleanuppolicies.kyverno.io
[CustomResourceDefinition] clustercleanuppolicies.kyverno.io
[CustomResourceDefinition] clusterpolicies.kyverno.io
[CustomResourceDefinition] policies.kyverno.io
[CustomResourceDefinition] policyexceptions.kyverno.io
[ConfigMap] kyverno

release "kyverno" uninstalled
```

```bash
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
kubectl delete ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b --wait=false
kubectl get crd -o name | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
kubectl get clusterrole,clusterrolebinding -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
```

<!-- gate: output -->
```text
namespace "p18-02-kyverno" deleted
namespace "p18-02-exceptions" deleted
namespace "p18-02-team-a" deleted
namespace "p18-02-team-b" deleted
```

Step 28 counts what is left. Each count is zero.

```bash
echo "namespaces: $(kubectl get ns --no-headers 2>/dev/null | grep -c p18-02-)"
echo "kyverno CRDs: $(kubectl get crd -o name 2>/dev/null | grep -cE 'kyverno\.io|wgpolicyk8s\.io')"
echo "kyverno webhooks: $(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -ci kyverno)"
echo "kyverno cluster roles: $(kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -ci kyverno)"
```

<!-- gate: output -->
```text
namespaces: 0
kyverno CRDs: 0
kyverno webhooks: 0
kyverno cluster roles: 0
```

## Cited, not run

The chapter relies on these, and the lab does not run them. Each line gives
the source.

- **The mTLS layer** of the defence-in-depth page. The lab installs no mesh.
  [11.04](../11-advanced-production-patterns/04-service-mesh.md) runs strict
  mTLS and a default-deny AuthorizationPolicy on kind. Upstream:
  [Istio AuthorizationPolicy](https://istio.io/latest/docs/reference/config/security/authorization-policy/).
- **The runtime layer and the audit-log arm of the loop.** The lab installs no
  Falco and reads no audit log.
  [05.08](../05-security/08-audit-detection-and-incident-response.md) runs Falco
  with Falcosidekick. Upstream:
  [Falco container setup](https://falco.org/docs/setup/container/).
- **A TTL-based expiry for a PolicyException.** The lab turns the cleanup
  controller off and checks a date with a script. Kyverno's cleanup controller
  removes a resource that carries the label `cleanup.kyverno.io/ttl` at the
  time it names, per the
  [cleanup policy page](https://release-1-18-0.kyverno.io/docs/policy-types/cleanup-policy/),
  which is the release 1.18 copy and does not mention PolicyException. Whether
  the label expires a `policies.kyverno.io` PolicyException was not checked.
  The [exceptions guide][exceptions] documents no expiry field.
- **The legacy `kyverno.io` kinds.** `ClusterPolicy` and the
  `kyverno.io/v2` PolicyException are not run, because Kyverno 1.20 no longer
  executes them. Upstream: the [migration guide][migration] and the chart
  3.10.0 `values.yaml`, which blocks an install while they exist unless
  `upgrade.acknowledgeLegacyPoliciesNotEnforced` is true.
- **The rollback from Deny to Warn.** The step 13 patch with the list reversed.
  It is the same call with different values. The `validationActions` values
  are in the [CRD][vpol-crd].
- **Pod Security `warn` and `audit`, a Trivy ignore entry that expires, and a
  CNI that does not enforce NetworkPolicy.** The rows of the guardrail table
  that the lab does not exercise. Sources:
  [Pod Security Admission][psa],
  [05.09](../05-security/09-running-security-on-a-platform-team.md#an-entry-and-how-trivy-reads-its-date)
  and the [NetworkPolicy docs][netpol].

## How it works under the hood

This section covers four mechanisms the lab depends on. Each one is easy to
assume and easy to get wrong, so the lab checks each one with a captured
result.

### ValidatingPolicy autogen and background evaluation

A ValidatingPolicy is written against the Pod. Kyverno generates the same rule
for the pod controllers that create Pods, so one policy covers a Deployment as
well as its Pods. Autogen is on by default for all supported controllers
(`autogen.podControllers.enabled` defaults to true, and the controllers list
defaults to all supported pod controllers; the CRD's examples are DaemonSet,
Deployment, Job, StatefulSet, ReplicaSet, ReplicationController and CronJob).
The lab does not switch it on.
Autogen is why `kyverno apply` can judge a Deployment manifest on disk, as
step 3 does, before anything reaches the cluster.

Autogen is not what lets step 11 report on `legacy-batch`, a workload that was
already running before the policy existed. That is background evaluation. The
CRD's `evaluation.background.enabled` defaults to true and applies the rules to
existing resources. The report is not a live check at the moment of an apply.
It is the policy evaluated against the objects that already exist, and a
`fail` on a row means the workload's pod template breaks the rule.

### Warn, Audit and Deny

The `validationActions` field decides what the engine does with a failing
request or a failing existing object. There are three values:

- **Deny** refuses the request. The client gets an error and nothing is
  stored.
- **Warn** admits the request and reports the failure to the client in an HTTP
  `Warning` header with code 299. kubectl prints that header as a `Warning:`
  line, as step 10 shows.
- **Audit** admits the request and records the result in the policy reports, a
  PolicyReport or ClusterPolicyReport. Nobody sees it at apply time. It is seen
  by reading the reports later.

Deny and Warn may not be used together in one policy. The lab uses
`["Warn","Audit"]` while the policy is a guardrail and `["Deny","Audit"]` once
it is a gate. Audit stays in both, because it is the action that records
results in the reports, and the lab reads those reports before it promotes the
policy.

### How a PolicyException is matched

A PolicyException does not change the policy. It tells the engine to skip a
rule for a matching object. The engine checks two things:

1. `spec.policyRefs` names the policy and, through `kind`, the type of policy
   it belongs to. An exception that names a different policy never matches.
2. `spec.matchConditions` holds CEL expressions. The exception applies only
   when they all evaluate to true for the object under review.

When it matches, the report records a `skip` result with the message `rule is
skipped due to policy exception`, followed by the exception's namespace and
name. Step 19 shows that a second tag-pinned workload is still refused, which
means the exception matched one object and not the policy as a whole.

The PolicyException spec has no expiry field. Kyverno does not stop applying an
exception when a date passes. The guide's `exception-expires` annotation is
therefore a record, and a separate check has to read it. Step 20 shows that
check, and step 21 shows what the engine does without it.

PolicyExceptions are disabled by default. The lab turns them on with the chart
values `features.policyExceptions.enabled=true` and
`features.policyExceptions.namespace=p18-02-exceptions`, so exceptions are
accepted only from that one namespace. See the
[Kyverno exceptions guide][exceptions].

### NetworkPolicy is additive, and the CNI enforces it

A NetworkPolicy does nothing on its own. The Kubernetes API stores it, and the
cluster's network plugin (the CNI) reads it and enforces it. A cluster whose
CNI does not implement NetworkPolicy accepts the objects and drops none of the
traffic ([Part 02 ch.06](../02-networking/06-network-policies.md) and the
[NetworkPolicy docs][netpol]). kind has enforced NetworkPolicy since v0.24.0,
and its default CNI, kindnet, runs the policy engine, which is why step 26
shows a refused connection. On a cluster whose CNI does not enforce policy,
the intruder's request would still succeed, as it does in step 24, and nothing
would report the gap.

Policies are additive. If no policy selects a pod, all traffic to it is
allowed. Once one policy selects a pod for Ingress, only the traffic that some
policy allows gets through. The lab starts with a default-deny ingress policy
that selects every pod in `p18-02-team-a`, then adds one allow for the ledger
client. Traffic from the intruder in `p18-02-team-b` is refused, and the
client's traffic is not.

This is the layer that was missing in step 24. Pod Security and the Kyverno
gate both checked the intruder's spec, and both passed it. Neither one controls
which pods can open a connection to the ledger. The zero-trust idea that
covers this, from [NIST SP 800-207][nist], is micro-segmentation (section
3.1.2): resources are split into small zones, and each zone is reached only
through a gate. The NetworkPolicy is how the lab does that inside the cluster.
It is the guide's own reading. It does not meet tenet 2, which asks for
confidentiality, integrity and source authentication. A NetworkPolicy gives
none of the three, and mTLS, cited and not run here, is the control for them.

## Production notes

The lab is a single kind cluster with single-replica controllers. The points
below say what changes on a real cluster.

> **In production:** one admission replica is a lab choice. Step 8 installs
> the chart with `admissionController.replicas=1`. With one replica, a restart
> or a node loss leaves the admission webhook with no endpoint. Run at least
> two replicas, spread across nodes, before you rely on the gate.

> **In production:** pin every chart image by digest, as the lab does. A tag
> alone can be moved to a different image after you have reviewed it. The lab
> sets each image's tag value to `v1.20.0@sha256:...`, which pins the release
> and the digest together. Check the digest against the registry when you bump
> the chart, and record the digest in the same pull request as the version
> change.

> **In production:** moving Kyverno to 1.20 is a migration, not a bump. Kyverno
> 1.20 no longer executes `ClusterPolicy`, `Policy`, `CleanupPolicy`,
> `ClusterCleanupPolicy` or the legacy `PolicyException`, and chart 3.10.0
> blocks an install or an upgrade while any of them exists, unless you set
> `upgrade.acknowledgeLegacyPoliciesNotEnforced=true`. Setting it would leave
> those policies in the cluster and enforcing nothing. Convert them to
> ValidatingPolicy and the new PolicyException first, as the
> [migration guide][migration] describes. [Chapter
> 05.07](../05-security/07-admission-control-and-policy-as-code.md) pins chart
> 3.9.2 (app v1.19.2) and a `ClusterPolicy`, so it breaks on a bump to 1.20
> until it is converted.

> **In production:** a webhook with `failurePolicy: Fail` is a dependency of
> every write it matches. If the admission pod is down, the API refuses those
> writes. Scope the webhook with a `namespaceSelector`, so that it covers the
> namespaces it protects and nothing else. For a ValidatingPolicy, the same
> scope is `matchConstraints.namespaceSelector`. This chapter gives no
> break-glass path for admission. You need one before you enable a `Fail`
> webhook in a cluster that other teams use. Read the webhook side in
> [11.01](../11-advanced-production-patterns/01-admission-webhooks.md), then
> write the path down: who may disable the gate, how it is logged, and when it
> is switched back on.

> **In production:** an exception needs a scheduled check, not only a gate. The
> engine admits an exception that has passed its date, as step 21 shows. A cron
> job or a pipeline stage that reads the `exception-expires` annotation and
> fails when a date has passed is what enforces the expiry. Run it on a
> schedule, and send the result to the owner, not only to a log.

> **In production:** champion time is a management commitment. A security
> champion who is given the role without hours is a name on a list. The OWASP
> Security Champions page gives 20% of a role as an example of the time that
> management should agree. Agree the number in writing, and review it when the
> team's load changes. The champion review scope in this chapter is the
> guide's own rule, not an upstream standard.

## Quick Reference

The secure forms only. Each block is a fragment, and the hands-on above shows
the complete manifests.

```yaml
# the guardrail, then the gate: one field, and Audit stays on
spec:
  validationActions: [Warn, Audit]   # guardrail: warn and record
  # validationActions: [Deny, Audit] # gate: refuse and record
```

```yaml
# an exception record: the approver writes it, an expiry check reads it
metadata:
  annotations:
    security.example/exception-reason: "<why the control cannot apply yet>"
    security.example/exception-owner: "<the owning team>"
    security.example/exception-approver: "<the platform approver>"
    security.example/exception-expires: "<YYYY-MM-DD, within 12 months>"
spec:
  policyRefs:
    - name: <policy name>
      kind: ValidatingPolicy
  matchConditions:
    - name: <condition name>
      expression: "object.metadata.namespace == '<namespace>' && object.metadata.name.matches('<name pattern>')"
```

```yaml
# a namespace that starts closed: default-deny ingress, then one allow
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

| Question | Command |
|---|---|
| What does the live policy do? | `kubectl get validatingpolicies.policies.kyverno.io <name> -o jsonpath='{.spec.validationActions}'` |
| Promote the guardrail to a gate | `kubectl patch validatingpolicies.policies.kyverno.io <name> --type merge -p '{"spec":{"validationActions":["Deny","Audit"]}}'` |
| Would a pull request pass the rule? | `kyverno apply <policy>.yaml --resource <manifest>.yaml` (exit 1 on a failure) |
| What may this identity do? | `kubectl auth can-i <verb> <resource> -n <namespace> --as=<identity>` |
| Which workloads fail the policy? | `kubectl get policyreports.wgpolicyk8s.io -A` |
| Which exceptions have lapsed? | `bash expiry-check.sh` (step 20) |

Before you promote a guardrail to a gate, check each of these. They are the
guide's own criteria.

- Every in-scope workload reports `pass`, or an approved `skip` with a record.
- The date is announced to the teams that will be refused.
- The policy is scoped to the namespaces it protects.
- Audit stays on after Deny.
- Someone is named to read the reports and to decide each exception.

## Test your understanding

> Try each before opening the answer. The act of trying is the exercise; the
> answer is the check.

1. **Why does the gate keep `Audit` in `validationActions`, and what do you
   check before you move the policy from `[Warn, Audit]` to `[Deny, Audit]`?**
    <details><summary>Show answer</summary>

    Audit records the result for every object the policy evaluates, including
    workloads that were already running. Step 11 shows `legacy-batch` and
    `report-export` failing in the reports, even though only the second was new.
    Without Audit, a Deny gate would stop new writes and leave the existing
    failures invisible. Before promoting, check the reports for every `fail` row,
    fix or record each one, and only then patch to `["Deny","Audit"]`. The lab
    fixed `legacy-batch` in step 12 and promoted in step 13.

    </details>

2. **The exception in step 18 has a date in an annotation. What enforces it,
   and what did step 21 show about the engine?** (security dimension)
    <details><summary>Show answer</summary>

    Nothing in Kyverno enforces it. The PolicyException spec has no expiry
    field. The guide's own check, `expiry-check.sh`, reads the
    `exception-expires` annotation and exits 1 when the date has passed. Step 20
    showed that check name the lapsed exception. Step 21 then applied
    `batch-import-v2.yaml` as the deployer, and the engine still honoured the
    exception, because it does not read the date. The expiry is only real when a
    scheduled check acts on it.

    </details>

3. **The intruder passed Pod Security and the Kyverno gate and still reached
   the ledger. Which assumption failed, and which layer fixed it?** (security
   dimension)
    <details><summary>Show answer</summary>

    The assumption that failed was that admission control limits what a pod can
    reach. Pod Security and the Kyverno gate both checked the intruder's spec
    and both admitted it, because it ran as `restricted` and named its image by
    digest. Neither one controls connections between pods. The layer that fixed
    it was the NetworkPolicy. Step 25 added a default-deny ingress policy and
    one allow for the ledger client. Step 26 showed the intruder refused with a
    timed-out `wget`, and the ledger client still getting `ledger-ok`.

    </details>

4. **Name the three Team Topologies interaction modes. Which one does a
   platform team use to roll out a new policy, and which to hand off a
   self-service exception request?**
    <details><summary>Show answer</summary>

    Collaboration, X-as-a-Service and facilitating. Per the
    [Team Topologies key concepts][tt], collaboration is two teams working
    together for a defined period to discover new things, X-as-a-Service is one
    team providing something that another consumes, and facilitating is one team
    helping and mentoring another. A policy rollout fits collaboration at the
    start, while the team learns what the policy should check, and
    X-as-a-Service afterwards, once the gate is something teams consume. An
    exception request fits X-as-a-Service: the team asks the platform approver
    for a decision, and the record is the service. Reading the modes this way is
    the guide's own choice, not a rule the Team Topologies page gives.

    </details>

5. **Map one control in this lab to one NIST SP 800-207 tenet, and say why the
   mapping is the guide's own reading.**
    <details><summary>Show answer</summary>

    One mapping: the default-deny NetworkPolicy with one allow (step 25) maps to
    micro-segmentation (section 3.1.2 of the publication) and to the
    least-privilege sentence of tenet 3. It does not map to tenet 2, which asks
    that communication protect confidentiality and integrity and provide source
    authentication. A NetworkPolicy does none of those, and mTLS is the control
    for them. Another is the per-identity checks in step 16, which map to
    tenet 6, authentication and authorization are strictly enforced before
    access.
    NIST SP 800-207 states the tenets as general principles. It does not name
    Kubernetes objects, the lab's policies, or steps. The link from a tenet to a
    specific NetworkPolicy is the guide's reading of the document, and another
    author could map the same control to a different tenet.

    </details>

## Further reading

- Matthew Skelton and Manuel Pais, *Team Topologies* (IT Revolution Press). The
  book behind the [key concepts][tt] page used for the three interaction modes.
- *Site Reliability Engineering* (O'Reilly), chapter 15, [Postmortem
  Culture][sre-pm]: blameless postmortems, and how a finding becomes a record.
- [NIST SP 800-207, Zero Trust Architecture][nist]: the source of the seven
  tenets and of the policy engine and enforcement components.
- [NIST NCCoE DevSecOps notional reference model][nccoe]: seven SDLC phases,
  with security and monitoring as persistent services.
- [OWASP Security Champions][owasp-champions]: nomination, management
  agreement and the 20% example.
- [Kyverno ValidatingPolicy][vpol]: the policy type, its `validationActions`
  and autogen.
- [Kyverno policy exceptions][exceptions]: enabling exceptions, the namespace
  flag and matching.
- [Kyverno migration to CEL][migration]: why `ClusterPolicy` is replaced and
  how PolicyException changed.
- [Kubernetes ValidatingAdmissionPolicy][vap]: the built-in equivalent, with
  the same Deny and Warn rule.
- [Kubernetes Pod Security Admission][psa]: the enforce, audit and warn modes.
- [Kubernetes network policies][netpol]: additive policies, and the note that
  a CNI must implement them.

[05-03]: ../05-security/03-supply-chain.md
[05-05]: ../05-security/05-kernel-isolation.md
[11-04]: ../11-advanced-production-patterns/04-service-mesh.md
[13-04]: ../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md
[nist]: https://csrc.nist.gov/pubs/sp/800/207/final
[nccoe]: https://pages.nist.gov/nccoe-devsecops/example-implementation-1-2/notational-reference-model.html
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[psa]: https://kubernetes.io/docs/concepts/security/pod-security-admission/
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[vpol]: https://kyverno.io/docs/policy-types/validating-policy/
[vpol-crd]: https://github.com/kyverno/kyverno/releases/download/v1.20.0/policies.kyverno.io_validatingpolicies.yaml
[exceptions]: https://kyverno.io/docs/guides/exceptions/
[migration]: https://kyverno.io/docs/guides/migration-to-cel/
[owasp-champions]: https://owasp.github.io/www-project-security-culture/stable/4-Security_Champions
[tt]: https://teamtopologies.com/key-concepts
[sre-pm]: https://sre.google/sre-book/postmortem-culture/
