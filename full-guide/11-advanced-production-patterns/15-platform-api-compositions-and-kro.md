# 15: The platform API: compositions, kro and self-service inference

> A model team should be able to ask for an inference endpoint in one short
> object. The platform turns that object into the Deployment, the Service, the
> disruption budget, the monitor, the route and the queue. This chapter builds
> that API twice, as a Crossplane v2 composition and as a kro graph, adds Score
> as a workload spec, and names what each one trusts: the controller that
> writes the children, the Composition that says what they are, and the
> version history that every live request depends on.

**Estimated time:** ~45 min read · ~25 min hands-on (the lab is scripted: in the
recorded run the lab step took about 2 min and the whole job about 3.5 min)

**Prerequisites:** [11.10](10-platform-engineering.md): the Crossplane install
and the paved road, which this chapter does not repeat ·
[11.02](02-operator-development.md): controllers and reconcile loops ·
[12.16][c1216]: the shared GPU quota and Kueue · [05.02][c0502]: the baseline
and the `restricted` level

**You'll know after this:**

- choose the layer that owns a platform API, and defend the choice by its
  failure mode
- write an XRD, a go-templating Composition and a request at two API versions
- say which rights the controller that writes the children holds, and check
  them with `kubectl auth can-i`
- move a request between Composition revisions on purpose, and say when a
  version change strands the requests that are already running
- render a Composition offline and fail a pull request on the diff
- block a delete that a request still needs with a Usage, and show the refusal
- debug a request that the GPU quota refuses with `crossplane resource trace`
- write the same API as a kro ResourceGraphDefinition, and say what alpha
  means for adopting it
- show what Score leaves out, and add it back with a patch template

**Tier A (kind).** The hands-on runs on a disposable kind cluster that you own.
Crossplane and kro install cluster-scoped controllers, so run it only against
a cluster you own, never a shared one.

<!-- tags: platform-engineering, crossplane, kro, score, self-service, inference, composition, api-design -->

## Why this exists

[Chapter 11.10](10-platform-engineering.md) installed Crossplane and used it to
expand one request into a namespace with guardrails. That showed the mechanism.
It did not give a model team an API they can call, and it did not say who
answers for what the expansion creates.

[Chapter 12.08][c1208] described a scaffolder template that is meant to produce
a namespace, a LocalQueue, an InferenceService scaffold and a quota for a model
team. It does not build the API that such a template would call. A description
of an API is not an API, and nothing in it says who owns the children a request
creates.

This chapter builds the API a model team calls: a self-service
`InferenceEndpoint`. One request expands into a Deployment, a Service, a
PodDisruptionBudget, a ServiceMonitor, an HTTPRoute and a Kueue LocalQueue. The
chapter builds it twice, as a Crossplane v2 composition and as a kro graph, and
it runs score-k8s, the reference implementation of the Score spec, for the
workload side. Each one has a request, an expansion, a status and a version
history. The threats are the same for the two builds, and the chapter says
where they differ.

Two chapters that follow take the questions further: [11.13][c1113] on a CRD
API that lasts, and [11.14][c1114] on controller engineering.

## Mental model

An API built on a controller has four parts:

- **Request.** The object a team writes. It holds a few fields the team owns,
  such as a model name, a replica count and a number of GPUs.
- **Expansion.** The rules that turn a request into child objects: a Deployment,
  a Service, a disruption budget, a queue. In Crossplane the expansion is a
  Composition. In kro it is a ResourceGraphDefinition.
- **Status.** What the expansion reached. A request reports its children's state
  through conditions, so a team can see that its endpoint is waiting for quota
  without reading the controller's logs.
- **Version history.** Every change to the expansion and to the request format,
  recorded in a way that shows which requests run which version.

The team sees the request and treats it as the product. The security boundary
is the expansion. The controller that writes each child decides its security
context, the rights it runs with, the quota it draws on and whether anyone may
delete it. Whoever owns the expansion owns every child's security context, even
when the team wrote four lines.

So read each child as something the request caused, and ask what the controller
can do to it. A child with more rights than the team holds, a child that
outlives its request, and a child that a caller needs and can delete are all
findings against the expansion. The team does not own them.

Score is the spec the workload comes from. A Score file says what the app needs:
its image, its ports and its resources. It does not say how the app runs. The
expansion has to add that, or the Pod goes out without the baseline from
[01.01][c0101].

## Threats and controls

Each threat below is specific to an API that expands requests. In each one the
request looks correct while the platform's guarantee has already broken.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| The controller that writes the children holds more rights than the request needs | Grant the controller only the kinds its expansion creates, and check the grant with `can-i` | [11.10](10-platform-engineering.md), [05.07][c0507] |
| A bad Composition edit reaches every live request | Revisions, a Manual update policy where a change must roll out slowly, and a render diff in CI | [Step 6](#step-6-composition-revisions-one-rollout-one-request-held-back) |
| A version change strands requests that are already running | Keep the old version served until requests move, and move them on purpose | [Step 5](#step-5-a-second-api-version-with-the-old-request-kept); [11.13][c1113] |
| A caller deletes a child that another request still needs | A Usage object that refuses the delete and shows who depends on the child | [Step 8](#step-8-a-usage-refuses-a-delete) |
| One request drains the shared GPU quota | A ResourceQuota per tenant namespace, owned by the platform and not by the team | [12.16][c1216] |
| A workload spec has no security context | The expansion, or a patch template, writes the baseline into every Pod it creates | [05.02][c0502] |
| An alpha API changes under the platform | Pin each version, and turn an alpha flag on only with a recorded reason | [What alpha means for adopting kro](#what-alpha-means-for-adopting-kro) |

Each threat, with its evidence, follows.

**1. The controller's rights.** The Crossplane chart's core ClusterRole is
wide. In chart 2.5.0 it grants `get`, `list`, `watch`, `create`, `update`,
`patch` and `delete` on Secrets in every namespace, and every verb on
CustomResourceDefinitions (read from `helm template` with
`rbacManager.deploy=false`). In the lab, `kubectl auth can-i get secrets -A`
as the Crossplane service account answered yes. The same ClusterRole covers
Deployments, Services and ServiceAccounts, but not the XR type, the
PodDisruptionBudget, the ServiceMonitor, the HTTPRoute or the LocalQueue.
Without the RBAC manager, the Crossplane documentation says you "must manually
grant Crossplane access to any kind of resource you wish to compose", so the
lab names the kinds in one ClusterRole of its own. kro has a default that is
wider still. Its `rbac.mode` defaults to `unrestricted`, which the chart
describes as full access to all resources. The lab ran kro in `aggregation`
mode, and `kubectl auth can-i get secrets -A` answered no for the same Secrets
read. The controller's rights are the rights an attacker gets if the
controller is compromised, so treat them as part of the API's design and
check them with `can-i`.

**2. A bad Composition edit.** Every edit to a Composition creates a
CompositionRevision with a new number. A request follows the Composition's
revisions according to its `compositionUpdatePolicy`, which defaults to
`Automatic`. Set `Manual` on a request when a change should reach that request
only when someone moves it. Selecting revisions by label, with
`compositionRevisionSelector`, lets a group of requests move together. The
docs describe that, and the lab does not run it. These fields sit under
`spec.crossplane` on the request, so anyone who can write the request can set
them, whether to pin a revision with a known flaw or to name another
Composition. A control the requester can edit is a convenience, not a
boundary. The [XRD page][xrd] documents `enforcedCompositionRef`,
`defaultCompositionRef` and `defaultCompositionUpdatePolicy` as XRD settings.
It says `enforcedCompositionRef` makes every composite resource use a specific
Composition, and that `defaultCompositionUpdatePolicy` sets a default. Nothing
cited says either one stops a requester from setting `Manual` or from naming
an old revision of the enforced Composition, which is the threat above. Holding
the revision choice needs a control on the request itself. RBAC grants verbs on
a whole resource and not on a field, so it can only withhold write access to
the request from the requester, for example when a pipeline creates requests on
the team's behalf. A ValidatingAdmissionPolicy on the XR type ([05.07][c0507])
can reject a request whose `spec.crossplane` sets a policy or a revision. The
lab ran none of these, and the XRD page shows the XRD settings in its v1
examples, so check the v2 field path before you rely on one. Render the Composition in CI
with `crossplane composition render`, and review the diff against the version
on the main branch before it merges. Revision garbage collection is an alpha
feature behind a flag.

**3. A version change.** An XRD has one referenceable version, and a
Composition names it in `compositeTypeRef`. That field is immutable on a
Composition, so a move to a new referenceable version needs a new Composition,
and every existing request stops matching the old one once the XRD
flips (step 5), so create the new Composition first and repoint
`compositionRef` straight after. The lab showed both sides (step 5). Changing `compositeTypeRef` on an existing Composition
was refused with `spec.compositeTypeRef: Invalid value: Value is immutable`.
After the XRD moved its referenceable version to `v1beta1`, a request that
still used the `v1alpha1` Composition showed `Synced=False`, with the message
`referenced composition is not compatible with this composite resource`. A new
Composition for `v1beta1`, and a patch of `spec.crossplane.compositionRef` on
the request, put it right. Across versions, the schema of each version may not
change an existing field. A breaking change needs a conversion webhook, or a
new XRD, which is what Crossplane recommends.

**4. A child a request still needs.** Crossplane's Usage object, in the
`protection.crossplane.io/v1beta1` API, records that one object depends on
another. The chart turns Usage support on by default through `usages.enabled`,
and the feature is still beta. In the lab, deleting a Deployment that a Usage
protected was refused (step 8) by the admission webhook
`nousages.protection.crossplane.io`. The Deployment also got the label
`crossplane.io/in-use=true`, so anyone who lists it can see why. The chart's
`webhooks.usage.failurePolicy` decides what happens when the webhook itself
cannot answer. The chart default is `Fail`, and it is one setting for the whole
`crossplane-no-usages` webhook, not a choice per child. The chart's own comment
on the value says the webhook has wildcard rules, and that `Ignore` exists for
managed offerings that reject `Fail`-policy webhooks with wildcard rules, such
as Azure AKS cluster stop. So under `Fail` an outage of the Crossplane pods can
refuse deletes well beyond the protected objects. The lab did not read the
webhook's rules, so run `kubectl get validatingwebhookconfiguration
crossplane-no-usages -o yaml` on your cluster before you rely on the exact
scope. `Ignore` trades that for a window in which a protected object can be
deleted.

**5. The shared GPU quota.** A request for more GPUs than its namespace allows
is refused by the ResourceQuota. The Deployment then reports a `ReplicaFailure`
condition, and its message names the quota that refused the pod. In the lab the
message named the quota, so the team could see which limit it hit. The platform
must own that quota, not the team: a team that can edit its own ResourceQuota
can raise its share of the cluster. The expansion also creates a Kueue
LocalQueue for each endpoint. The lab shows that Kueue accepts the queue, and
[12.16][c1216] covers how queues share a GPU fleet.

**6. A workload with no security context.** A Score file has no security
context, and score-k8s writes none. In the lab, a server dry run of its output
into a namespace labelled `restricted` printed a warning that the Deployment
would violate `restricted:latest`. The API server accepted the Deployment,
because Pod Security admission applies its `enforce` mode only to Pods and not
to workload resources ([Pod Security admission][psa]). The Pods that the
Deployment makes would be refused. The Pod Security Standards are in the
[Kubernetes documentation][pss], and [05.02][c0502] shows the level at work.
The score-k8s project has patch templates, which emit JSON patch operations
over the manifests it generates. Its README names injecting security context
restrictions as one use. The platform has to apply the baseline to every Pod it
makes, not only the ones a reviewer remembers to check.

**7. Alpha APIs.** kro's API is `v1alpha1`, and the project says it "may
introduce breaking changes". The chart serves only that version. Crossplane
2.5 adds three alpha features, each behind a flag and off by default:
composition revision garbage collection, OCI references for pipeline
functions, and function-controlled deletion. Each one changes what a request
can rely on. Turn one on only with a written reason, pin the version it was
tested against, and test the expansion again on every upgrade. The lab turns
none of them on. Crossplane asks for one minor version at a time, so an
upgrade is a series of steps, not one jump.

## Choosing the layer that owns the API

A platform API is a contract. An application team writes a short request,
and the platform turns that request into every object the workload needs.
Before you build one, decide which layer owns the contract. Each layer costs
a different amount to keep true after the first release, and the cost shows
up as drift, as a broken upgrade, or as a rollout nobody expected.

The matrix below finishes the composition-versus-operator comparison that
[13.02][c1302] starts. Each row answers the same five questions.

| Option | Who writes it | How it versions | How it is tested | Failure mode | Choose it when |
|---|---|---|---|---|---|
| Raw manifests | The application team, by hand | Git history of each file | Schema check and a server-side dry run | Drift, and each team copies the baseline by hand | One or two objects, and no rules shared across teams |
| Helm values | The application team, from a chart the platform owns | Chart version and values file | `helm template` output reviewed in CI | Values set what the chart does not check | Many teams need the same objects with small changes |
| CRD plus controller ([11.02][c1102]; [11.14][c1114]) | The platform team, as code | The CRD's served versions and the controller release | Controller tests against a cluster | A bug in the controller changes every object it owns | The logic is more than templates can express, and a team owns the controller |
| Crossplane composition | The platform team, as an XRD and a Composition | XRD versions and Composition revisions | `crossplane composition render` offline, then Usage and `resource trace` at run time | An Automatic policy moves every request to a new revision at once | A platform API is needed and Crossplane already runs |
| kro ResourceGraphDefinition | The platform team, as one RGD | The instance CRD's versions, and kro's own API, which is v1alpha1 | CEL is checked against the real schemas when the RGD is applied | kro may introduce breaking changes to its API | You want a shorter definition and accept an alpha API |
| Kyverno generate or ApplicationSet | Policy authors for Kyverno, the GitOps team for ApplicationSet | With the policy, or with the template that generates the object | The policy's own tests, and the sync result for ApplicationSet | A generated object drifts from the rule or template that made it | The need is to create or check objects, not to define a new API |

Chapter [11.10][c1110] covers the paved road that a Crossplane install
serves. The rows above are about who owns the contract.

Defend the choice by maintenance cost and failure mode, not by how short the
first version looks. The lab in this chapter ran the same API through two
layers. Crossplane gave it versions, revisions, an offline render, Usage and
trace. Two served versions, v1alpha1 and v1beta1, sat side by side, and a
request written at the old version kept working (step 5). A change to a
Composition became a new revision, and one request stayed on the old revision
because its policy was Manual (step 6). A render and a diff caught a changed
argument before it reached a cluster (step 7). A Usage refused the delete of a
protected Deployment (step 8). That is more to write and more to upgrade: the
Composition file is 165 lines, and the XRD at two versions is 44. Crossplane
asks for upgrades one minor version at a time, so the platform team owns that
cadence.

kro is shorter. The RGD holds the schema and the expansion together in 133
lines. The deliberate typo in step 11 was caught when the RGD was applied: the
RGD went to Inactive, with a CEL type-check error that names the field. That
failure is early and cheap. The cost is the API itself. kro's own API is
v1alpha1, and the project says it may introduce breaking changes, so an API
built on kro can need rework when kro's API moves. Choose kro when you accept
that churn and can absorb it. The lab did not look for the features in the
Crossplane list above in kro, so the chapter does not say kro lacks them.

The inference parts of this API sit on earlier chapters. This section links
to them and does not repeat them.

- [12.13][c1213] covers the engine, and the metrics that the ServiceMonitor
  scrapes.
- [12.15][c1215] covers routing. In the lab the HTTPRoute points at a Gateway
  that is not installed, so the route is accepted and routes nothing. Its
  HOSTNAMES column is empty in the transcript, and the request's `status.url`
  is the address of the Service.
- [12.16][c1216] covers the queue that the LocalQueue joins. The lab's
  LocalQueue points at the ClusterQueue `p11-15-gpus`.
- [12.18][c1218] covers release and metering, which a later version of this
  API would carry.
- [12.06][c1206] covers model serving itself, which the API wraps.

### Kratix, in a paragraph

Kratix is an open-source platform framework from Syntasso, under the
Apache-2.0 license. The lab did not run it. In its model, a Promise is the
contract between the platform team and the application teams. It offers a
self-service API and the workflows behind that API. Read the project's own
documentation at [docs.kratix.io][kratix] before you weigh it against the
rows above. This chapter does not run it, because it is a third API layer with
its own workflow runner, outside the one request the chapter builds.

### Score is a different axis

Score is a workload spec that a developer writes. It is not a platform API.
It describes the workload, and it leaves the platform details to whatever
runs it. Score is a CNCF Sandbox project, accepted on 2024-07-08
([CNCF project page][scorecncf]). The lab runs score-k8s, the reference
implementation, in step 12. Its generate command writes a `manifests.yaml`
file. The output has a Service and a Deployment, and no security context at
all, so the platform still has to add the baseline, for example with score-k8s
patch templates, which the [score-k8s README][scorek8s] describes. Step 12
shows both runs.

Score answers "what does this workload need". The composition answers "what
does the platform build for it". The two can sit together, and they do not
replace each other.

## Diagrams

### Diagram A: a request becomes seven children (Mermaid)

The developer applies one request. The platform's composite resource, which
the lab calls chat-alpha, runs a function pipeline. The pipeline first runs
go-templating, which writes the children, and then auto-ready, which decides
when the request is Ready. Every child carries the label
crossplane.io/composite=chat-alpha, so one label query finds all seven.

```mermaid
flowchart LR
  R["Request: InferenceEndpoint chat-alpha"] --> X["Composite resource"]
  X --> P["Pipeline step 1: go-templating"]
  P --> P2["Pipeline step 2: auto-ready"]
  P --> D["Deployment"]
  P --> A["ServiceAccount"]
  P --> S["Service"]
  P --> B["PodDisruptionBudget"]
  P --> M["ServiceMonitor"]
  P --> H["HTTPRoute"]
  P --> L["LocalQueue"]
```

The seven children are the Deployment, the ServiceAccount, the Service, the
PodDisruptionBudget, the ServiceMonitor, the HTTPRoute and the LocalQueue. Step
4 checks that the request is Ready and has all seven of them. The Deployment is the only
child with a Pod, and the template writes the baseline into it. Auto-ready
only reports whether the children are up. It does not check their security.

### Diagram B: an XRD with two versions and Composition revisions (ASCII)

The XRD serves two versions. v1alpha1 is served but not referenceable, so a
Composition cannot name it. v1beta1 is served and referenceable, and it is
the version that Compositions point at. The Composition inferenceendpoint-beta
has two revisions. Revision 1 renders --max-num-seqs=4, and revision 2
renders --max-num-seqs=8. The two requests below show how a policy decides
which revision they use.

```
XRD inferenceendpoints.platform.bookstore.example.com
  v1alpha1   served, not referenceable   requests only
  v1beta1    served, referenceable       storage, Composition target

Composition inferenceendpoint-beta
  revision 1   inferenceendpoint-beta-60fe6ef   --max-num-seqs=4
  revision 2   inferenceendpoint-beta-bdc2161   --max-num-seqs=8

Requests (v1beta1)
  chat-alpha   policy Automatic   follows the newest revision (2)
  chat-beta    policy Manual      pinned to revision 1, then to revision 2
```

Step 5 shows the two versions in the generated CRD, the refused edit of
`compositeTypeRef` and the `Synced=False` condition on the stranded request.
Step 6 shows the two revisions of `inferenceendpoint-beta` and which request
follows which. The revision names above are the ones the recorded run
produced.

### Diagram C: the kro graph (Mermaid)

The RGD declares one instance kind, `InferenceEndpoint`, and a graph of the
objects it creates for each instance. Every node is a resource template. The
LocalQueue node carries an includeWhen condition, which decides whether that
node is created at all. In the lab, the chat-kro instance gets a LocalQueue,
and the chat-kro-cpu instance does not. Its Deployment, Service,
PodDisruptionBudget, ServiceMonitor and HTTPRoute are still created.

```mermaid
flowchart TD
  I["InferenceEndpoint instance"] --> D["Deployment"]
  I --> S["Service"]
  I --> B["PodDisruptionBudget"]
  I --> M["ServiceMonitor"]
  I --> H["HTTPRoute"]
  I --> L["LocalQueue (includeWhen)"]
```

Step 11 applies the RGD and shows it Active and Ready, then lists the two
instances. kro checks the status expressions in the RGD against the real
schemas when the RGD is created. That is why the typo in that step never
reached an instance: the RGD went to Inactive instead, with the CEL error in
its status. The lab did not test what Crossplane does with the same mistake in
a Composition, so the chapter makes no comparison.

## Hands-on with the Bookstore

This part runs the platform API on a one-node kind cluster. The lab is
[labs/11-15.sh][lab-script], and every output block below is copied from its
recording, [evidence/11-15.txt][lab-evidence], in the order the recording shows
it, except the memory block in the lab header, which step 13 prints. A line
that reads `# ...` marks lines left out. The commands are in `bash`
blocks. A step that fails on purpose is labelled deliberate, in the script and
here.

The script is 1,013 lines, and about half of it is manifests (533 of the 1,013
lines): the Composition, the RGD, the XRDs and the ClusterRoles. The script
writes each manifest to a file and applies it. This part prints a manifest in
full where a step first applies it. Five files are not printed again. Four
Compositions are derived from a printed one, and the typo RGD is derived from
the RGD, each by the change that its step states. The downloads, which are the
Gateway API and ServiceMonitor manifests, the Kueue chart, the Crossplane
chart and the two tool binaries, are not printed, and their URLs and SHA-256
values are in the script. A fence without a `kind:` line is a fragment or a
values file.

**Run it with its script.** The blocks below show what
[labs/11-15.sh](../examples/security-lab/labs/11-15.sh) runs, so do not paste
them as they stand.

**To run it yourself.** Create the guide's kind cluster, as the header of
[cluster-restricted-default.yaml][kind-config]
says, from the `full-guide/` directory. Then run the script from the
repository root, with that cluster as the current kubectl context:

```bash
bash full-guide/examples/security-lab/labs/11-15.sh
```

The script refuses any context whose name does not start with `kind-`. It
needs a local Docker engine, because `crossplane composition render` runs its
functions in Docker, and it refuses a remote one. It also needs `kubectl`,
`helm`, `curl`, `jq` and `tar`. The script installs and removes everything
itself, and it fetches the two tool binaries into a temporary directory.

### Lab header

**Lab tier:** A (kind). **Recording:** a runner recording, not the lab host:
[run 50452000387][run-url]. Run it only against a kind cluster that you own.

- Cluster: kind v0.33.0 with one node, on the `kindest/node` image for
  Kubernetes v1.37.0, pinned by the digest in the block after this list.
- Kubernetes v1.37.0, kubectl v1.37.2, Helm v3.22.1.
- Crossplane 2.5.0 (core image and chart), crossplane CLI v2.5.1.
- function-go-templating v0.13.3, function-auto-ready v0.7.5.
- kro 0.10.0 (alpha), Kueue 0.21.1, Gateway API v1.7.0, score-k8s 0.25.0.
- The runner was `ubuntu-latest` with 4 vCPU and about 16 GiB of memory, and
  the job went through `lab-on-runner.yml`.
- Cleanup: step 14 of the script is the cleanup, and an exit trap removes the
  rest. The CRDs of Gateway API, the ServiceMonitor, Kueue, Crossplane and kro
  stay in the cluster, so delete the kind cluster when you are done.

```text
kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
```

The kind node is a container. In the recorded run the lab step took about 2
minutes, and the whole job about 3.5 minutes, on the runner. The render check in
step 7 runs its function containers on the host's Docker, so the script
refuses a remote Docker engine.

**Memory,** measured on the node container with `docker stats`, control plane
included. Step 13 of the script prints it at the end:

```bash
for f in mem-crossplane-installed mem-crossplane-loaded top-crossplane mem-kro-loaded top-kro; do printf '%s: ' "$f"; echo; cat $f.txt; done
```

<!-- gate: output -->
```text
bookstore-control-plane memory 1.014GiB / 15.61GiB
# ...
bookstore-control-plane memory 1.259GiB / 15.61GiB
# ...
outside kube-system: 193 MiB
# ...
bookstore-control-plane memory 1.192GiB / 15.61GiB
# ...
outside kube-system: 122 MiB

peak memory of the node container over the whole run: 1283 MiB
```

The node container used 1.014 GiB after the Crossplane install, 1.259 GiB with
three endpoints, and 1.192 GiB with kro and its endpoints, Kueue included. The
sampled peak was 1283 MiB. The workloads outside `kube-system` used 193 MiB
with Crossplane, and 122 MiB with kro. The memory pressure counter that the
script read from `/proc/pressure/memory` stood at 26 microseconds in total
for `some` and 23 for `full`. All of that is under the 4.4 GiB that
[12.20][c1220] counts as free on a 7 GiB laptop. The figures leave out Docker's
own overhead and the containers that `crossplane composition render` starts,
which the lab did not measure.

**What did not work the first time.** Run 1 on the runner hung until the 60
minute cancel. A wait loop in the script ran a command substitution before the
step was printed, so the loop never ended. Every wait in the script is now
bounded. Three more things failed on the way, and the lab handles all of them.

- kro refused the first ResourceGraphDefinition. Its `readyWhen` named
  `schema`, which kro does not accept there, and the RGD stayed in state
  `Inactive`. Each `readyWhen` in the lab's RGD refers to its own resource
  only.
- Deleting the XRD failed. Its CRD stayed until the Crossplane service account
  had `deletecollection` on the XR resource, because the RBAC manager is off
  (step 3 grants it, and step 10 shows the delete).
- The CLI names in older examples are out of date. In v2.5.1 the commands are
  `crossplane composition render` and `crossplane resource trace`, and not
  `crossplane render` or `crossplane beta trace`.

### Steps 1 and 2: the tools, the kinds an endpoint expands to, and the fake GPU

Step 1 downloads the crossplane CLI and score-k8s at a pinned release and
checks each against a SHA-256 before the lab uses it. The script prints one
line per check, and it cuts each digest short, so the line below is short on
purpose. The Crossplane CLI is also checked against the checksum file the
project publishes beside it. The score-k8s download is checked against its pin
only.

<!-- gate: output -->
```text
crossplane CLI v2.5.1: sha256 00e56a7a40750d8e... matches the pin and the published file
score-k8s 0.25.0: sha256 d691abfee3916eef... matches the pin only
```

```bash
kubectl version --client | head -1; helm version --short; crossplane version --client; score-k8s --version | head -1
```

<!-- gate: output -->
```text
Client Version: v1.37.2
v3.22.1+gd6c1a0e
Client Version: v2.5.1
score-k8s 0.25.0 (go1.27.5 - linux/amd64)
```

Step 2 adds the kinds that an endpoint depends on. Gateway API gives the
`HTTPRoute` kind, and the prometheus-operator CRD gives the `ServiceMonitor`
kind. Kueue gives the `LocalQueue` and `ClusterQueue` kinds. Each download is
checked against a pinned SHA-256 in the same way.

<!-- gate: output -->
```text
Gateway API v1.7.0 standard install: sha256 4e2602c4cbe1afbc... matches the pin only
ServiceMonitor CRD (prometheus-operator v0.96.0): sha256 df0799848d7fcb2b... matches the pin only
Kueue chart 0.21.1: sha256 10041fa9d285d08f... matches the pin only
```

Every third-party install gets a namespace first, labelled at `restricted`, the
lowest Pod Security level that its pods run under. The script creates six
namespaces, one for each part of the lab. This is the first, and the other five
(`p11-15-kueue`, `p11-15-kro`, `p11-15-xp`, `p11-15-kro-demo` and
`p11-15-score`) carry the same three labels under their own names. The labels
are explained in [05.02][c0502].

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-15-crossplane
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

<!-- gate: output -->
```text
namespace/p11-15-crossplane
namespace/p11-15-kueue
namespace/p11-15-kro
namespace/p11-15-xp
namespace/p11-15-kro-demo
namespace/p11-15-score
```

Next the script applies the two CRDs, and then Kueue from its chart. The first
command prints the number of lines Gateway API wrote, which is a quick check
that the apply ran.

```bash
kubectl apply --server-side -f gw.yaml | wc -l; kubectl apply --server-side -f sm.yaml
```

<!-- gate: output -->
```text
12
customresourcedefinition.apiextensions.k8s.io/servicemonitors.monitoring.coreos.com serverside-applied
```

The Kueue values pin the controller image by its index digest and carry the
Kueue configuration. The chart's other defaults already run under the
`restricted` namespace, so the values set nothing else about security.

```yaml
controllerManager:
  manager:
    image:
      tag: v0.21.1@sha256:2e8b74146b0fc77b12135413f6e7f081cf525c02cf72966bdb74d8b712cb21cb
managerConfig:
  controllerManagerConfigYaml: |-
    apiVersion: config.kueue.x-k8s.io/v1beta2
    kind: Configuration
    health: {healthProbeBindAddress: ":8081"}
    metrics: {bindAddress: ":8443"}
    webhook: {port: 9443}
    leaderElection: {leaderElect: true, resourceName: c1f6bfd2.kueue.x-k8s.io}
    integrations: {frameworks: ["batch/job"]}
    resources: {excludeResourcePrefixes: ["cpu", "memory"]}
```

```bash
helm upgrade --install kueue kueue.tgz -n p11-15-kueue --wait --timeout 8m -f kueue-values.yaml | grep -E '^(NAME|STATUS)'
```

<!-- gate: output -->
```text
NAME: kueue
NAMESPACE: p11-15-kueue
STATUS: deployed

the Kueue webhooks answer
```

#### The fake GPU

The kind node has no GPU. Kueue admits a GPU workload against a count of
`nvidia.com/gpu`, so the script adds that count to the node's status. The
kubelet copies a capacity it finds in the node status into `allocatable`, and
the scheduler treats an extended resource as an opaque integer. The method
follows the Kubernetes task on
[extended resources on a node][ext]. The node name `bookstore-control-plane` is
the one the harness cluster uses.

```bash
kubectl patch node "bookstore-control-plane" --subresource=status --type=json -p '[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"2"}]' | cut -d' ' -f1
```

<!-- gate: output -->
```text
node/bookstore-control-plane
```

```bash
kubectl get node "bookstore-control-plane" -o jsonpath='{.status.allocatable.nvidia\.com/gpu}{"\n"}'
```

<!-- gate: output -->
```text
2
```

Then the script applies `platform.yaml`. It holds the Kueue ResourceFlavor and
ClusterQueue, and for each of the two endpoint namespaces a ResourceQuota that
caps `requests.nvidia.com/gpu` at 2 and a default-deny NetworkPolicy. The
platform owns the quota and the policy, so a request cannot change them. The
two namespaces appear twice in the output for that reason.

```yaml
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: p11-15-gpu}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: p11-15-gpus}
spec:
  namespaceSelector: {}
  resourceGroups:
    - coveredResources: [nvidia.com/gpu]
      flavors:
        - name: p11-15-gpu
          resources: [{name: nvidia.com/gpu, nominalQuota: 2}]
---
apiVersion: v1
kind: ResourceQuota
metadata: {name: gpus, namespace: p11-15-xp}
spec:
  hard: {requests.nvidia.com/gpu: "2"}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-15-xp}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: ResourceQuota
metadata: {name: gpus, namespace: p11-15-kro-demo}
spec:
  hard: {requests.nvidia.com/gpu: "2"}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: p11-15-kro-demo}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
```

```bash
kubectl apply -f platform.yaml
```

<!-- gate: output -->
```text
resourceflavor.kueue.x-k8s.io/p11-15-gpu created
clusterqueue.kueue.x-k8s.io/p11-15-gpus created
resourcequota/gpus created
networkpolicy.networking.k8s.io/default-deny created
resourcequota/gpus created
networkpolicy.networking.k8s.io/default-deny created
```

The baseline in [02.06](../02-networking/06-network-policies.md) asks for a
default-deny NetworkPolicy and explicit allow rules in every namespace. This
lab does not meet it in full, and the gaps are these. The four namespaces
`p11-15-crossplane`, `p11-15-kueue`, `p11-15-kro` and `p11-15-score` carry no
NetworkPolicy. The lab applied no policy to any of the four and tested no
network path in them. For the Kueue namespace there is a reason to be careful:
[12.20][c1220] recorded a default-deny policy in its Kueue namespace that
blocked the controller's calls to the API server (`dial tcp 10.96.0.1:443: i/o
timeout`), which is egress and not webhook ingress. A NetworkPolicy rule can
select pods, namespaces or IP blocks ([NetworkPolicy docs][netpol]), so a
policy for these namespaces needs its allow rules written and tested before
it is applied. The two endpoint namespaces are default-deny with no allow
rule at all, so the paths that Prometheus uses to scrape an endpoint and that
a Gateway uses to route to it are blocked. The lab never sent traffic to an
endpoint, so the block did not show. A real expansion would add allow rules
for scrape and route, and the Cited, not run list has them.

An `InferenceEndpoint` expands to seven child objects: a Deployment, a
ServiceAccount, a Service, a PodDisruptionBudget, a ServiceMonitor, an
HTTPRoute and a LocalQueue. Step 4
shows them created by one request.

### Step 3: Crossplane under restricted, two functions and one ClusterRole

Step 3 installs Crossplane into `p11-15-crossplane`, which carries the
`restricted` labels from step 2. The chart values follow [11.10][c1110], which
explains them, so this part does not repeat that. The flags below are the ones
this lab adds. The image tag takes the index digest of the v2.5.0 core image.
The RBAC manager is turned off, and the two `--set-json` flags set the pod and
container security contexts that the chart exposes.

The chart is the one download that gets its own check here. The script
fetches `crossplane-2.5.0.tgz` from the chart repository, compares it with a
pinned SHA-256, and installs from the file, so a changed file in the
repository cannot reach the cluster. The pin matches the digest that the
repository index lists for 2.5.0. The script compares the file with the pin
only.

<!-- gate: output -->
```text
Crossplane chart 2.5.0: sha256 bba8762b21d33c76... matches the pin only
```

```bash
helm install crossplane ./crossplane-chart.tgz --namespace p11-15-crossplane --wait --timeout 8m \
  --set rbacManager.deploy=false --set image.tag="v2.5.0@sha256:c94d330a1a9db1d407ee3d8f163d8ac3bd9ae0872a3fa3e81381575fe6e05957" \
  --set-json 'podSecurityContextCrossplane={"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'securityContextCrossplane={"runAsUser":65532,"runAsGroup":65532,"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' | grep -E '^(NAME|STATUS)'
```

<!-- gate: output -->
```text
NAME: crossplane
NAMESPACE: p11-15-crossplane
STATUS: deployed
```

With `rbacManager.deploy=false`, Crossplane gets no rights beyond the chart's
own ClusterRole. The Crossplane documentation puts it this way: without the
RBAC manager, "you must manually grant Crossplane access to any kind of
resource you wish to compose". See the [Compositions page][comp]. The lab
grants those rights itself, in one ClusterRole of its own, and binds it to the
`crossplane` service account with a ClusterRoleBinding. The role lists the XR
resource, with `deletecollection` for the XRD deletion in step 10, and the seven
kinds the Composition creates. The documented alternative is a ClusterRole with
the label `rbac.crossplane.io/aggregate-to-crossplane: "true"`, which the lab
does not use.

The two functions run as pods of their own. A `DeploymentRuntimeConfig` gives
those pods the baseline, as [11.10][c1110] does for provider pods. Each
function is pinned by package digest:

- `function-go-templating` v0.13.3, digest
  `sha256:583ec9f23a14bc4834e4dd4db9ea97fbe92b44828c30f7c79ed6443bca06008b`.
- `function-auto-ready` v0.7.5, digest
  `sha256:28feeeb3309b63657bb37b1de32956ebf963f44d3bc71a0ce7d042b4a127ec6b`.

```yaml
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata:
  name: p11-15-restricted
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: package-runtime
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              resources:
                requests: {cpu: 50m, memory: 64Mi}
                limits: {memory: 256Mi}
              volumeMounts:
                - {name: tmp, mountPath: /tmp}
          volumes:
            - {name: tmp, emptyDir: {}}
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-go-templating
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-go-templating:v0.13.3@sha256:583ec9f23a14bc4834e4dd4db9ea97fbe92b44828c30f7c79ed6443bca06008b
  runtimeConfigRef: {name: p11-15-restricted}
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-auto-ready
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-auto-ready:v0.7.5@sha256:28feeeb3309b63657bb37b1de32956ebf963f44d3bc71a0ce7d042b4a127ec6b
  runtimeConfigRef: {name: p11-15-restricted}
```

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-15-crossplane-composes
rules:
  - apiGroups: [platform.bookstore.example.com]
    resources: [inferenceendpoints, inferenceendpoints/status]
    verbs: [get, list, watch, create, update, patch, delete, deletecollection]
  - apiGroups: [""]
    resources: [services]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["apps"]
    resources: [deployments]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [""]
    resources: [serviceaccounts]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["policy"]
    resources: [poddisruptionbudgets]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["monitoring.coreos.com"]
    resources: [servicemonitors]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["gateway.networking.k8s.io"]
    resources: [httproutes]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["kueue.x-k8s.io"]
    resources: [localqueues]
    verbs: [get, list, watch, create, update, patch, delete]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-15-crossplane-composes
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: p11-15-crossplane-composes}
subjects:
  - {kind: ServiceAccount, name: crossplane, namespace: p11-15-crossplane}
```

```bash
kubectl apply -f functions.yaml -f xp-rbac.yaml
```

<!-- gate: output -->
```text
deploymentruntimeconfig.pkg.crossplane.io/p11-15-restricted created
function.pkg.crossplane.io/function-go-templating created
function.pkg.crossplane.io/function-auto-ready created
clusterrole.rbac.authorization.k8s.io/p11-15-crossplane-composes created
clusterrolebinding.rbac.authorization.k8s.io/p11-15-crossplane-composes created
```

```bash
kubectl wait --for=condition=Healthy function/function-go-templating function/function-auto-ready --timeout=300s
```

<!-- gate: output -->
```text
function.pkg.crossplane.io/function-go-templating condition met
function.pkg.crossplane.io/function-auto-ready condition met
```

The ClusterRole is the only grant the lab adds. It names the kinds the
Composition creates and nothing else.

#### Why there is no provider-kubernetes

[11.10][c1110] installs provider-kubernetes and wraps each object in a
Kubernetes `Object`. Crossplane v2 does not need that wrapper for built-in
kinds. A Composition can compose any Kubernetes resource, so this lab composes
the Deployment, Service and the others directly. See the
[Crossplane v2 what's new page][xpnew]. The provider is still the form to use
for an external cloud resource, and it stays in 11.10. This lab does not install
it.

### Step 4: the API at version v1alpha1

Step 4 creates the API. Three objects make it: an XRD that declares the
`InferenceEndpoint` kind, a Composition that turns one request into children,
and one request. The XRD is `apiextensions.crossplane.io/v2` with
`scope: Namespaced`, which is the default in v2. Its group is
`platform.bookstore.example.com`. Its one version is `v1alpha1`, served and
referenceable. The script builds the XRD from a header and one block per
version, and a second version arrives in step 5. The XRD rules are in the
[XRD reference][xrd]. The spec fields are `model`, which is required and
at most 63 characters, and `replicas`, from 1 to 3 with a default of 1. The
status carries the endpoint's `url`.

```yaml
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: inferenceendpoints.platform.bookstore.example.com
spec:
  scope: Namespaced
  group: platform.bookstore.example.com
  names: {kind: InferenceEndpoint, plural: inferenceendpoints}
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: [model]
              properties:
                model: {type: string, maxLength: 63}
                replicas: {type: integer, minimum: 1, maximum: 3, default: 1}
            status:
              type: object
              properties:
                url: {type: string}
```

```bash
kubectl apply -f xrd-alpha.yaml
```

<!-- gate: output -->
```text
compositeresourcedefinition.apiextensions.crossplane.io/inferenceendpoints.platform.bookstore.example.com created
```

```bash
kubectl wait --for=condition=Established xrd/inferenceendpoints.platform.bookstore.example.com --timeout=120s
```

<!-- gate: output -->
```text
compositeresourcedefinition.apiextensions.crossplane.io/inferenceendpoints.platform.bookstore.example.com condition met
```

#### The Composition

The Composition is one function pipeline. `function-go-templating` renders the
seven children from the request, and `function-auto-ready` decides when the
request is ready. The inline template reads the request from
`.observed.composite.resource`. The Deployment child carries the whole
baseline: a ServiceAccount of its own with no token, `runAsNonRoot` with a numeric user and group,
the `RuntimeDefault` seccomp profile, no privilege escalation, a read-only root
filesystem with an `emptyDir` for `/tmp`, all capabilities dropped, and
requests with a memory limit. The fields are explained in [01.01][c0101]. The
image is `llm-d-inference-sim` v1.1.0, pinned by digest. The template reads
`gpus`, which the `v1alpha1` schema does not have yet, so no request in step 4
gets a GPU limit.

The file is one document, printed here in two blocks. The first holds the
Composition around the template, and the second holds the Go template text,
which sits in the file under `template: |` with the 12 spaces of indentation
it has there. The template is Go template text and not YAML until the function
has run it, so it is shown as text. To write the file by hand, paste the second
block in place of the comment line in the first. The script keeps it as one
template, `composition.tpl`, and fills in its three values with `mkcomp`.

```yaml
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: inferenceendpoint-alpha
spec:
  compositeTypeRef:
    apiVersion: platform.bookstore.example.com/v1alpha1
    kind: InferenceEndpoint
  mode: Pipeline
  pipeline:
    - step: render
      functionRef:
        name: function-go-templating
      input:
        apiVersion: gotemplating.fn.crossplane.io/v1beta1
        kind: GoTemplate
        source: Inline
        inline:
          template: |
            # The Go template text sits here, as printed in the next block.
    - step: ready
      functionRef:
        name: function-auto-ready
```

```text
            {{- $xr := .observed.composite.resource }}
            {{- $name := $xr.metadata.name }}
            {{- $ns := $xr.metadata.namespace }}
            {{- $replicas := $xr.spec.replicas | default 1 | int }}
            {{- $gpus := $xr.spec.gpus | default 0 | int }}
            {{- $seqs := 4 }}
            {{- $obs := .observed.resources | default dict }}
            ---
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: deployment
              labels:
                app.kubernetes.io/name: {{ $name }}
            spec:
              replicas: {{ $replicas }}
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
              template:
                metadata:
                  labels:
                    app.kubernetes.io/name: {{ $name }}
                spec:
                  serviceAccountName: {{ $name }}
                  automountServiceAccountToken: false
                  securityContext:
                    runAsNonRoot: true
                    runAsUser: 65532
                    runAsGroup: 65532
                    seccompProfile:
                      type: RuntimeDefault
                  containers:
                    - name: engine
                      image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
                      args: ["--model={{ $xr.spec.model }}", "--port=8000", "--max-num-seqs={{ $seqs }}"]
                      ports:
                        - {name: http, containerPort: 8000}
                      readinessProbe:
                        httpGet: {path: /health/ready, port: 8000}
                        periodSeconds: 2
                      resources:
                        requests: {cpu: 50m, memory: 64Mi}
                        limits:
                          memory: 128Mi
                          {{- if gt $gpus 0 }}
                          nvidia.com/gpu: {{ $gpus }}
                          {{- end }}
                      securityContext:
                        allowPrivilegeEscalation: false
                        readOnlyRootFilesystem: true
                        capabilities: {drop: ["ALL"]}
                      volumeMounts:
                        - {name: tmp, mountPath: /tmp}
                  volumes:
                    - {name: tmp, emptyDir: {}}
            ---
            apiVersion: v1
            kind: ServiceAccount
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: serviceaccount
                {{- if hasKey $obs "serviceaccount" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            automountServiceAccountToken: false
            ---
            apiVersion: v1
            kind: Service
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: service
              labels:
                app.kubernetes.io/name: {{ $name }}
            spec:
              selector:
                app.kubernetes.io/name: {{ $name }}
              ports:
                - {name: http, port: 8000, targetPort: http}
            ---
            apiVersion: policy/v1
            kind: PodDisruptionBudget
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: pdb
                {{- if hasKey $obs "pdb" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              maxUnavailable: 1
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
            ---
            apiVersion: monitoring.coreos.com/v1
            kind: ServiceMonitor
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: servicemonitor
                {{- if hasKey $obs "servicemonitor" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              selector:
                matchLabels:
                  app.kubernetes.io/name: {{ $name }}
              endpoints:
                - {port: http, path: /metrics, interval: 15s}
            ---
            apiVersion: gateway.networking.k8s.io/v1
            kind: HTTPRoute
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: httproute
                {{- if hasKey $obs "httproute" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              parentRefs:
                - {name: inference, namespace: p11-15-gateway}
              rules:
                - matches:
                    - path: {type: PathPrefix, value: /{{ $ns }}/{{ $name }}}
                  backendRefs:
                    - {name: {{ $name }}, port: 8000}
            ---
            apiVersion: kueue.x-k8s.io/v1beta2
            kind: LocalQueue
            metadata:
              name: {{ $name }}
              namespace: {{ $ns }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: localqueue
                {{- if hasKey $obs "localqueue" }}
                gotemplating.fn.crossplane.io/ready: "True"
                {{- end }}
            spec:
              clusterQueue: p11-15-gpus
            ---
            apiVersion: {{ $xr.apiVersion }}
            kind: InferenceEndpoint
            status:
              url: http://{{ $name }}.{{ $ns }}.svc:8000
```

Readiness is the part most often wrong. `function-auto-ready` checks the
Deployment and the Service against their own health rules. For every other
kind it needs a `Ready` condition, and a PodDisruptionBudget, a ServiceMonitor,
an HTTPRoute and a LocalQueue do not always have one. So the template sets the
annotation `gotemplating.fn.crossplane.io/ready: "True"` once the child shows
up in the observed resources. The
[function-auto-ready README][far] lists the kinds it checks. The last document
of the template has the request's own type and only a `status`, which
`function-go-templating` writes to the request's status.

The HTTPRoute names a Gateway, `inference` in `p11-15-gateway`, that the lab
does not install. The route is accepted and routes nothing. Routing belongs to
[12.15][c1215].

Whoever owns the expansion owns the security context of every child, and the
identity of the Pod is part of it. The template therefore writes a
ServiceAccount child per endpoint, named after the request, and sets the
Deployment's `serviceAccountName` to it. The ServiceAccount has
`automountServiceAccountToken: false`, and so does the Pod, so the Pod holds no
credential for the API server. The baseline in [05.02][c0502] and the Pod
checklist in [01.01][c0101] ask for a ServiceAccount of its own, and the
paved-road policy in [11.10][c1110] refuses a Pod template that names
`default`. A Pod that ran as `default` would be refused by the guide's own
road. The ServiceAccount child carries the readiness annotation the same way
the PodDisruptionBudget does, because it has no status conditions for
`function-auto-ready` to read.

#### One request

The request is an `InferenceEndpoint` named `chat-alpha` in `p11-15-xp`. It
sets only `model`.

```yaml
apiVersion: platform.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-alpha
  namespace: p11-15-xp
spec:
  model: chat-sim
```

```bash
kubectl apply -f comp-alpha.yaml -f chat-alpha.yaml
```

<!-- gate: output -->
```text
composition.apiextensions.crossplane.io/inferenceendpoint-alpha created
inferenceendpoint.platform.bookstore.example.com/chat-alpha created
```

The request reports its state. The resource name carries the `v1alpha1`
version. Synced, Ready and Responsive are all `True` here. `Responsive` is
Crossplane's circuit-breaker condition for the request. If the request gets
too many watch events, the condition goes `False` with the reason
`WatchCircuitOpen`, and Crossplane throttles its reconciles. The defaults are
a burst of 100 events, a refill of 1 per second and a cooldown of 5 minutes
([Crossplane troubleshooting guide][xptsh]).

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com
```

<!-- gate: output -->
```text
NAME         SYNCED   READY   RESPONSIVE   COMPOSITION               AGE
chat-alpha   True     True    True         inferenceendpoint-alpha   4s
```

The children carry the label `crossplane.io/composite`, set to the request
name. The first command lists six of the seven kinds by that label. The Service
comes in the second.

```bash
kubectl -n p11-15-xp get deployments,serviceaccounts,poddisruptionbudgets,servicemonitors,httproutes,localqueues -l crossplane.io/composite=chat-alpha
```

<!-- gate: output -->
```text
NAME                         READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/chat-alpha   1/1     1            1           4s

NAME                        AGE
serviceaccount/chat-alpha   4s

NAME                                    MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
poddisruptionbudget.policy/chat-alpha   N/A             1                 1                     4s

NAME                                              AGE
servicemonitor.monitoring.coreos.com/chat-alpha   4s

NAME                                             HOSTNAMES   AGE
httproute.gateway.networking.k8s.io/chat-alpha               4s

NAME                                   CLUSTERQUEUE   PENDING WORKLOADS   ADMITTED WORKLOADS
localqueue.kueue.x-k8s.io/chat-alpha   p11-15-gpus    0                   0
```

```bash
kubectl -n p11-15-xp get services -l crossplane.io/composite=chat-alpha -o custom-columns=NAME:.metadata.name,PORT:.spec.ports[0].port,TARGET:.spec.ports[0].targetPort
```

<!-- gate: output -->
```text
NAME         PORT   TARGET
chat-alpha   8000   http
```

The PodDisruptionBudget shows `ALLOWED DISRUPTIONS 1` on an endpoint with one
replica. `maxUnavailable: 1` lets a drain evict the only Pod, so at the
default replica count this budget protects nothing. A real expansion would tie
the budget to the replicas, for example with `minAvailable`. The lab keeps the
simple form.

The request writes its URL to its status. The Service name and port in the URL
match the Service child. A check at the end of step 4 confirms that the request
is Ready and has seven children.

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com chat-alpha -o jsonpath='{.status.url}{"\n"}'
```

<!-- gate: output -->
```text
http://chat-alpha.p11-15-xp.svc:8000

check: step 4: the request is Ready and has seven children: ok
```

### Step 5: a second API version, with the old request kept

Once a request uses an API, a new field has to be added without breaking
that request. Step 5 adds `v1beta1` to the same XRD. The new version adds an
optional `gpus` field, from 0 to 2, with no default. `v1alpha1` stays served,
and it stops being referenceable, because only one version can be. The script
builds the second XRD from the same header and version block as the first.

Two rules from the [XRD page][xrd] set the order of the steps. A schema change
takes effect only after the Crossplane pod restarts. And the schema of each
version cannot change existing fields, so `v1beta1` can only add. The lab runs
Crossplane v2.5.0 ([release notes][v250]).

```yaml
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: inferenceendpoints.platform.bookstore.example.com
spec:
  scope: Namespaced
  group: platform.bookstore.example.com
  names: {kind: InferenceEndpoint, plural: inferenceendpoints}
  versions:
    - name: v1alpha1
      served: true
      referenceable: false
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: [model]
              properties:
                model: {type: string, maxLength: 63}
                replicas: {type: integer, minimum: 1, maximum: 3, default: 1}
            status:
              type: object
              properties:
                url: {type: string}
    - name: v1beta1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: [model]
              properties:
                model: {type: string, maxLength: 63}
                replicas: {type: integer, minimum: 1, maximum: 3, default: 1}
                gpus: {type: integer, minimum: 0, maximum: 2}
            status:
              type: object
              properties:
                url: {type: string}
```

```bash
kubectl apply -f xrd-beta.yaml
```

<!-- gate: output -->
```text
compositeresourcedefinition.apiextensions.crossplane.io/inferenceendpoints.platform.bookstore.example.com configured
```

```bash
kubectl wait --for=condition=Established xrd/inferenceendpoints.platform.bookstore.example.com --timeout=120s
```

<!-- gate: output -->
```text
compositeresourcedefinition.apiextensions.crossplane.io/inferenceendpoints.platform.bookstore.example.com condition met
```

```bash
kubectl get crd inferenceendpoints.platform.bookstore.example.com -o jsonpath='{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
```

<!-- gate: output -->
```text
v1alpha1 served=true storage=false
v1beta1 served=true storage=true
```

The storage version is now `v1beta1`. Moving objects already stored in another
version is a storage migration, which chapter [11.13][c1113]
covers.

The XRD page says: "Changing or expanding the XRD schema requires restarting
the Crossplane pod to take effect." The lab restarts it:

```bash
kubectl -n p11-15-crossplane rollout restart deploy/crossplane
```

<!-- gate: output -->
```text
deployment.apps/crossplane restarted
```

Next is a change the API must refuse. This step is deliberate. The script
writes `comp-alpha-edited.yaml`, the same Composition as before with one change,
`compositeTypeRef` pointed at `v1beta1`. The script builds every Composition
from one template with a function, `mkcomp`, that fills in three values: the
Composition's name, the version in `compositeTypeRef` and `--max-num-seqs`. The
diff below is between the two files the script writes.

```diff
7c7
<     apiVersion: platform.bookstore.example.com/v1alpha1
---
>     apiVersion: platform.bookstore.example.com/v1beta1
```

The field is immutable:

```bash
kubectl apply -f comp-alpha-edited.yaml
```

<!-- gate: output -->
```text
The Composition "inferenceendpoint-alpha" is invalid: spec.compositeTypeRef: Invalid value: Value is immutable
```

The refused edit changed nothing. The XRD's move of the referenceable version
to `v1beta1`, in the apply above, is what left the request on a Composition for
`v1alpha1`, and its `Synced` condition shows it:

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com chat-alpha -o jsonpath='{range .status.conditions[?(@.type=="Synced")]}{.status} {.reason} {.message}{"\n"}{end}'
```

<!-- gate: output -->
```text
False ReconcileError cannot configure composite resource: referenced composition is not compatible with this composite resource
```

The fix is a Composition for `v1beta1`, and a request that points at it. The
lab creates `inferenceendpoint-beta`, which differs from the first Composition
in its name and its `compositeTypeRef`, and it patches
`spec.crossplane.compositionRef` on the request:

```diff
4c4
<   name: inferenceendpoint-alpha
---
>   name: inferenceendpoint-beta
7c7
<     apiVersion: platform.bookstore.example.com/v1alpha1
---
>     apiVersion: platform.bookstore.example.com/v1beta1
```

```bash
kubectl apply -f comp-beta.yaml
```

<!-- gate: output -->
```text
composition.apiextensions.crossplane.io/inferenceendpoint-beta created
```

```bash
kubectl -n p11-15-xp patch inferenceendpoint.v1beta1.platform.bookstore.example.com chat-alpha --type=merge -p '{"spec":{"crossplane":{"compositionRef":{"name":"inferenceendpoint-beta"}}}}'
```

<!-- gate: output -->
```text
inferenceendpoint.platform.bookstore.example.com/chat-alpha patched
```

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com
```

<!-- gate: output -->
```text
NAME         SYNCED   READY   RESPONSIVE   COMPOSITION              AGE
chat-alpha   True     True    True         inferenceendpoint-beta   15s
```

With no request left on the old Composition, the lab deletes it:

```bash
kubectl delete composition inferenceendpoint-alpha
```

<!-- gate: output -->
```text
composition.apiextensions.crossplane.io "inferenceendpoint-alpha" deleted
```

Now the lab creates a `v1beta1` request, `chat-beta`, with one GPU and the
`Manual` update policy, which step 6 uses. It applies the `v1alpha1` manifest
for `chat-alpha` again, with one change: `replicas` is 2. The second request is
written at `v1beta1`, and the first is still written at `v1alpha1`.

```yaml
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-beta
  namespace: p11-15-xp
spec:
  model: chat-sim
  gpus: 1
  crossplane:
    compositionUpdatePolicy: Manual
```

```yaml
apiVersion: platform.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-alpha
  namespace: p11-15-xp
spec:
  model: chat-sim
  replicas: 2
```

```bash
kubectl apply -f chat-beta.yaml -f chat-alpha.yaml
```

<!-- gate: output -->
```text
inferenceendpoint.platform.bookstore.example.com/chat-beta created
inferenceendpoint.platform.bookstore.example.com/chat-alpha configured
```

```bash
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,REPLICAS:.spec.replicas,GPU:.spec.template.spec.containers[0].resources.limits.nvidia\\.com/gpu
```

<!-- gate: output -->
```text
NAME         REPLICAS   GPU
chat-alpha   2          <none>
chat-beta    1          1
```

The same two objects, read through each version:

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1alpha1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,APIVERSION:.apiVersion,GPUS:.spec.gpus
```

<!-- gate: output -->
```text
NAME         APIVERSION                                GPUS
chat-alpha   platform.bookstore.example.com/v1alpha1   <none>
chat-beta    platform.bookstore.example.com/v1alpha1   <none>
```

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,APIVERSION:.apiVersion,GPUS:.spec.gpus
```

<!-- gate: output -->
```text
NAME         APIVERSION                               GPUS
chat-alpha   platform.bookstore.example.com/v1beta1   <none>
chat-beta    platform.bookstore.example.com/v1beta1   1
```

Both versions are served and both requests are Ready. The v1alpha1 view of
`chat-beta` has no `gpus` value, because that version does not define the
field.

| Property | v1alpha1 | v1beta1 |
|---|---|---|
| Served | yes | yes |
| Storage version | no | yes |
| Referenceable | no | yes |
| `gpus` field | not defined | optional, no default |

Only one version can be referenceable at a time. The XRD moved that role to
`v1beta1`, so every Composition has to name the version it composes. The `None`
conversion strategy only rewrites `apiVersion` when serving a different
version, and it does not carry fields across ([CRD versioning][crdver]). The
`v1alpha1` view above shows no `gpus` value because the `v1alpha1` schema does
not define the field, and the structural schema prunes a field that a version
does not define.

That leaves a hazard for the people who run the platform. A client or tool
that reads `chat-beta` through `v1alpha1` and writes it back through
`v1alpha1` sends an object with no `gpus`, so the write silently removes the
new field. Move clients to the newest served version before a field that
matters is added. The lab did not run that read-modify-write, and it did not
add a field with a default. That case is not recorded, so the chapter makes
no claim about it.

A change that is not an addition is a breaking change. The XRD page points to
two options: a conversion webhook for a schema change, or a new XRD, which it
recommends for breaking changes. The lab runs neither. Both are cited, not
run.

### Step 6: Composition revisions, one rollout, one request held back

Every edit to a Composition creates a CompositionRevision, and so does a change
to a label or an annotation. A request follows the newest revision by default,
because `spec.crossplane.compositionUpdatePolicy` is `Automatic`. Set it to
`Manual` and the request stays on its revision. A request can also name a
revision with `spec.crossplane.compositionRevisionRef` ([revisions][rev]).

The lab has two requests on one Composition. `chat-alpha` is `Automatic`, and
`chat-beta` is `Manual`. Before the change, both sit on revision 1:

```bash
kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta
```

<!-- gate: output -->
```text
NAME                             REVISION   XR-KIND             XR-APIVERSION                            AGE
inferenceendpoint-beta-60fe6ef   1          InferenceEndpoint   platform.bookstore.example.com/v1beta1   4s
```

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,POLICY:.spec.crossplane.compositionUpdatePolicy,REVISION:.spec.crossplane.compositionRevisionRef.name
```

<!-- gate: output -->
```text
NAME         POLICY      REVISION
chat-alpha   Automatic   inferenceendpoint-beta-60fe6ef
chat-beta    Manual      inferenceendpoint-beta-60fe6ef
```

Revision 2 of the Composition raises `--max-num-seqs` from 4 to 8. It is the
same file with one value changed:

```diff
25c25
<             {{- $seqs := 4 }}
---
>             {{- $seqs := 8 }}
```

Apply it:

```bash
kubectl apply -f comp-beta-seqs8.yaml
```

<!-- gate: output -->
```text
composition.apiextensions.crossplane.io/inferenceendpoint-beta configured
```

```bash
kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta
```

<!-- gate: output -->
```text
NAME                             REVISION   XR-KIND             XR-APIVERSION                            AGE
inferenceendpoint-beta-60fe6ef   1          InferenceEndpoint   platform.bookstore.example.com/v1beta1   4s
inferenceendpoint-beta-bdc2161   2          InferenceEndpoint   platform.bookstore.example.com/v1beta1   0s
```

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com -o custom-columns=NAME:.metadata.name,POLICY:.spec.crossplane.compositionUpdatePolicy,REVISION:.spec.crossplane.compositionRevisionRef.name
```

<!-- gate: output -->
```text
NAME         POLICY      REVISION
chat-alpha   Automatic   inferenceendpoint-beta-bdc2161
chat-beta    Manual      inferenceendpoint-beta-60fe6ef
```

```bash
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,ARGS:.spec.template.spec.containers[0].args[2]
```

<!-- gate: output -->
```text
NAME         ARGS
chat-alpha   --max-num-seqs=8
chat-beta    --max-num-seqs=4
```

The `Automatic` request moved, and the `Manual` request stayed on revision 1.
The lab pins `chat-beta` to revision 2 on purpose:

```bash
kubectl -n p11-15-xp patch inferenceendpoints.v1beta1.platform.bookstore.example.com chat-beta --type=merge -p '{"spec":{"crossplane":{"compositionRevisionRef":{"name":"inferenceendpoint-beta-bdc2161"}}}}'
```

<!-- gate: output -->
```text
inferenceendpoint.platform.bookstore.example.com/chat-beta patched
```

```bash
kubectl -n p11-15-xp get deploy chat-alpha chat-beta -o custom-columns=NAME:.metadata.name,ARGS:.spec.template.spec.containers[0].args[2]
```

<!-- gate: output -->
```text
NAME         ARGS
chat-alpha   --max-num-seqs=8
chat-beta    --max-num-seqs=8
```

The patch names the newest revision. The script reads that name from the
revision list, and the transcript shows it. Pinning is the only thing that
moved `chat-beta`, and a check in the script records it. Two other ways to
manage revisions are cited, not run. A request can select revisions by label
with `spec.crossplane.compositionRevisionSelector.matchLabels`, and the
[docs][rev] use a `channel` label for that. Revision garbage collection is
alpha in v2.5.0, behind the `--enable-composition-revision-gc` flag
([release notes][v250]).

Read the patch above as the requester's power, not the platform's. The
`compositionUpdatePolicy` and `compositionRevisionRef` fields are on the
request, so a team that can write its request can pin it to an old revision or
unpin it. `enforcedCompositionRef` on the XRD fixes which Composition a
request uses, but the XRD page does not say it stops a request pinning an old
revision of that Composition. Holding the revision choice needs RBAC that
withholds write access to the request, or a ValidatingAdmissionPolicy on the
XR type that rejects `spec.crossplane` settings. The lab ran none of these,
so this is cited, not run.

### Step 7: crossplane composition render as a CI check

A Composition change can alter the output of every request that uses it, and
a diff of the Composition's YAML does not show that. The Crossplane CLI renders
a request offline, with its functions, and without a cluster. The lab keeps a
golden file, which is the output the author expects. CI renders again and
compares. The CLI runs the functions in Docker by default, so the runner needs
Docker ([command reference][cli]).

The render takes three input files. The functions file lists the two packages
by digest, without a runtime config, because the CLI starts them as local
containers and not as pods in a cluster. The request is a `v1beta1` endpoint
named `chat-render`.

```yaml
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-go-templating
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-go-templating:v0.13.3@sha256:583ec9f23a14bc4834e4dd4db9ea97fbe92b44828c30f7c79ed6443bca06008b
---
apiVersion: pkg.crossplane.io/v1
kind: Function
metadata:
  name: function-auto-ready
spec:
  package: xpkg.crossplane.io/crossplane-contrib/function-auto-ready:v0.7.5@sha256:28feeeb3309b63657bb37b1de32956ebf963f44d3bc71a0ce7d042b4a127ec6b
```

```yaml
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-render
  namespace: p11-15-xp
spec:
  model: chat-sim
  replicas: 2
  gpus: 1
```

The Composition is the file from step 6 with `--max-num-seqs=8`. The lab renders
with `--timeout=5m`, where the command reference gives a default of one minute.
The first render writes the golden file:

```bash
crossplane composition render render-xr.yaml render-composition.yaml render-functions.yaml --timeout=5m > golden.yaml; echo "exit=$?"
```

<!-- gate: output -->
```text
exit=0
```

The golden file holds the request and its seven children. This command prints
their kinds and names on one wrapped line, and the one after it counts the
non-empty lines:

```bash
grep -E '^(kind|  name):' golden.yaml | paste -sd' ' | fold -w 150
```

<!-- gate: output -->
```text
kind: InferenceEndpoint   name: chat-render kind: Deployment   name: chat-render kind: HTTPRoute   name: chat-render kind: LocalQueue   name: chat-ren
der kind: PodDisruptionBudget   name: chat-render kind: Service   name: chat-render kind: ServiceAccount   name: chat-render kind: ServiceMonitor   na
me: chat-render
```

```bash
grep -c . golden.yaml
```

<!-- gate: output -->
```text
254
```

The pull request changes `--max-num-seqs` from 8 to 16, so the Composition
file changes in one value, as before. CI renders the changed Composition with
the same XR and function files, then diffs the result against the golden file:

```bash
crossplane composition render render-xr.yaml render-composition.yaml render-functions.yaml --timeout=5m > candidate.yaml; echo "render exit=$?"
```

<!-- gate: output -->
```text
render exit=0
```

```bash
diff golden.yaml candidate.yaml; echo "diff exit=$? (1 means the check fails the pull request)"
```

<!-- gate: output -->
```text
80c80
<         - --max-num-seqs=8
---
>         - --max-num-seqs=16
diff exit=1 (1 means the check fails the pull request)

check: step 7: render is deterministic: ok
```

A rendered change makes `diff` exit 1, and that fails the pull request. An
author who means the change regenerates the golden file in the same pull
request, so the reviewer reads the new output next to the source change.

The check only works if the render is deterministic. Two renders of the same
inputs must give the same bytes, or every pull request would fail. The lab's
check, render is deterministic, rendered the unchanged Composition again and
compared it with the golden file. It passed. Keep the input files under
version control with the golden file, so the render can be repeated.

### Step 8: a Usage refuses a delete

A Usage is a record that something depends on a resource. Crossplane's Usage
type is in the `protection.crossplane.io/v1beta1` group. It has been beta
since Crossplane v1.19, and the chart turns it on with `usages.enabled`. `helm
show values` lists that value as beta and enabled by default. The
[Usage docs][usage] cover every field.

The Usage in this step says that the billing team's traffic is routed to the
`chat-beta` Deployment. Its `spec.of` names the protected resource, and that
field is required. A Usage covers resources in its own namespace unless `of`
sets `namespace`. While the Usage exists, the admission webhook
`nousages.protection.crossplane.io` refuses a delete of the resource, and
Crossplane puts the label `crossplane.io/in-use=true` on the resource. The
webhook's failure policy is the chart value `webhooks.usage.failurePolicy`,
which takes `Fail` or `Ignore`.

The Usage is applied first, and the table then shows it as ready:

```yaml
apiVersion: protection.crossplane.io/v1beta1
kind: Usage
metadata:
  name: chat-beta-deployment
  namespace: p11-15-xp
spec:
  of:
    apiVersion: apps/v1
    kind: Deployment
    resourceRef:
      name: chat-beta
  reason: "the billing team's traffic is routed to this engine"
```

```bash
kubectl apply -f usage.yaml
```

<!-- gate: output -->
```
usage.protection.crossplane.io/chat-beta-deployment created
```

```bash
kubectl -n p11-15-xp get usages.protection.crossplane.io
```

<!-- gate: output -->
```
NAME                   DETAILS                                               READY   AGE
chat-beta-deployment   the billing team's traffic is routed to this engine   True    0s
```

The next command is a deliberate action. It deletes the protected Deployment,
and the webhook refuses the delete and quotes the reason from the Usage:

```bash
kubectl -n p11-15-xp delete deployment chat-beta
```

<!-- gate: output -->
```
Error from server (This resource is in-use by 1 usage(s), including the *v1beta1.Usage "chat-beta-deployment" (in namespace "p11-15-xp") with reason: "the billing team's traffic is routed to this engine".): admission webhook "nousages.protection.crossplane.io" denied the request: This resource is in-use by 1 usage(s), including the *v1beta1.Usage "chat-beta-deployment" (in namespace "p11-15-xp") with reason: "the billing team's traffic is routed to this engine".
```

The label is on the Deployment itself, so anyone who finds the object can see
why it will not go:

```bash
kubectl -n p11-15-xp get deployment chat-beta -o jsonpath='{.metadata.labels.crossplane\.io/in-use}{"\n"}'
```

<!-- gate: output -->
```
true
```

The Usage goes next, so that the teardown in step 10 meets no protection. The
lab did not test what happens to a request's deletion while a Usage still
guards one of its children, so remove the Usage first. The check line records
that the Deployment survived the refused delete:

```bash
kubectl -n p11-15-xp delete usages.protection.crossplane.io chat-beta-deployment
```

<!-- gate: output -->
```
usage.protection.crossplane.io "chat-beta-deployment" deleted from p11-15-xp namespace

check: step 8: the Deployment survived the refused delete: ok
```

### Step 9: a request the quota refuses, and crossplane resource trace

The namespace has a ResourceQuota named `gpus`. It caps
`requests.nvidia.com/gpu` at 2, and `chat-beta` holds one of those GPUs. The
next request is a deliberate failure: it asks for two GPUs while one is
already held, so the quota refuses its Pod. The request is applied, and the
first sign of trouble is not in the request's own status:

```yaml
apiVersion: platform.bookstore.example.com/v1beta1
kind: InferenceEndpoint
metadata:
  name: chat-big
  namespace: p11-15-xp
spec:
  model: chat-sim
  gpus: 2
```

```bash
kubectl apply -f chat-big.yaml
```

<!-- gate: output -->
```
inferenceendpoint.platform.bookstore.example.com/chat-big created
```

`crossplane resource trace` follows the request down to the resources it
composes. The command is beta in the CLI. Here the trace says the request is
Synced and not Ready, and that it is waiting on a Deployment. The children
show no status, and the trace does not give a reason:

```bash
crossplane resource trace inferenceendpoint.v1beta1.platform.bookstore.example.com/chat-big -n p11-15-xp
```

<!-- gate: output -->
```
NAME                                          SYNCED   READY   STATUS
InferenceEndpoint/chat-big (p11-15-xp)        True     False   Creating: Unready resources: deployment
├─ Deployment/chat-big (p11-15-xp)            -        -       
├─ HTTPRoute/chat-big (p11-15-xp)             -        -       
├─ LocalQueue/chat-big (p11-15-xp)            -        -       
├─ ServiceMonitor/chat-big (p11-15-xp)        -        -       
├─ PodDisruptionBudget/chat-big (p11-15-xp)   -        -       
├─ ServiceAccount/chat-big (p11-15-xp)        -        -       
└─ Service/chat-big (p11-15-xp)               -        -       
```

The reason is in the Deployment's own status. Its `ReplicaFailure` condition
names the quota that refused the Pod:

```bash
kubectl -n p11-15-xp get deploy chat-big -o jsonpath='{.status.conditions[?(@.type=="ReplicaFailure")].message}{"\n"}'
```

<!-- gate: output -->
```
pods "chat-big-5b6f4c5767-vmzk8" is forbidden: exceeded quota: gpus, requested: requests.nvidia.com/gpu=2, used: requests.nvidia.com/gpu=1, limited: requests.nvidia.com/gpu=2
```

The fix belongs in the request. Two GPUs become one, which fits the quota with
`chat-beta` holding one:

```bash
kubectl -n p11-15-xp patch inferenceendpoints.v1beta1.platform.bookstore.example.com chat-big --type=merge -p '{"spec":{"gpus":1}}'
```

<!-- gate: output -->
```
inferenceendpoint.platform.bookstore.example.com/chat-big patched
```

The three endpoints are now Ready, and the quota table shows 2 of 2 held. In
this recording the `RESPONSIVE` column reads `True` for all three. In the
previous recording of this lab, before the ServiceAccount child was added,
`chat-alpha` read `False` at this point while `SYNCED` and `READY` stayed
`True`. The Crossplane guide ties a `False` there to reconcile thrashing, so
read it as a signal and not as noise. Neither recording captured the
condition's reason or message, so the chapter cannot say whether it was
`WatchCircuitOpen` or name the object whose events tripped the breaker. The command
that reads the message is:

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com chat-alpha -o jsonpath='{.status.conditions[?(@.type=="Responsive")]}'
```

The table of the three endpoints:

```bash
kubectl -n p11-15-xp get inferenceendpoints.v1beta1.platform.bookstore.example.com
```

<!-- gate: output -->
```
NAME         SYNCED   READY   RESPONSIVE   COMPOSITION              AGE
chat-alpha   True     True    True         inferenceendpoint-beta   30s
chat-beta    True     True    True         inferenceendpoint-beta   15s
chat-big     True     True    True         inferenceendpoint-beta   3s
```

```bash
kubectl -n p11-15-xp describe resourcequota gpus | grep -E 'requests.nvidia.com/gpu'
```

<!-- gate: output -->
```
requests.nvidia.com/gpu  2     2
```

The LocalQueue in each endpoint shows only that Kueue accepts the queue. It
does not decide who gets the GPUs when several queues compete for them. Fair
sharing between queues is covered in [chapter 12.16][c1216].

Next are the rights the Crossplane controller holds. Each question goes to the
API server with `kubectl auth can-i`, which answers for the service account
and not for the chart. The first one is the right to check, because a
compromised controller would use it:

```bash
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-crossplane:crossplane
```

<!-- gate: output -->
```
yes
```

```bash
kubectl auth can-i create deployments -n p11-15-xp --as=system:serviceaccount:p11-15-crossplane:crossplane
```

<!-- gate: output -->
```
yes
```

```bash
kubectl auth can-i create nodes --as=system:serviceaccount:p11-15-crossplane:crossplane 2>/dev/null
```

<!-- gate: output -->
```
no
```

The controller may read Secrets in every namespace. The chart's ClusterRole
grants that, and so it is a right the platform team has to review. The
controller may create Deployments in the endpoint namespace, which the
Composition needs. It may not create Nodes.

### Step 10: Crossplane out, so that kro is measured alone

Crossplane is removed before kro is installed. Two controllers that compose
the same kinds in the same namespaces would make the kro numbers mean nothing.
The endpoints go first, with a wait so that the Usages and the composed
resources clear. The XRD goes next, then the Composition, the functions and
the chart:

```bash
kubectl -n p11-15-xp delete inferenceendpoints.v1beta1.platform.bookstore.example.com --all --wait=true --timeout=300s
```

<!-- gate: output -->
```
inferenceendpoint.platform.bookstore.example.com "chat-alpha" deleted from p11-15-xp namespace
inferenceendpoint.platform.bookstore.example.com "chat-beta" deleted from p11-15-xp namespace
inferenceendpoint.platform.bookstore.example.com "chat-big" deleted from p11-15-xp namespace
```

```bash
kubectl delete xrd inferenceendpoints.platform.bookstore.example.com --wait=false
```

<!-- gate: output -->
```
compositeresourcedefinition.apiextensions.crossplane.io "inferenceendpoints.platform.bookstore.example.com" deleted
```

```bash
kubectl get xrd,crd inferenceendpoints.platform.bookstore.example.com 2>&1 | tail -2
```

<!-- gate: output -->
```
Error from server (NotFound): compositeresourcedefinitions.apiextensions.crossplane.io "inferenceendpoints.platform.bookstore.example.com" not found
Error from server (NotFound): customresourcedefinitions.apiextensions.k8s.io "inferenceendpoints.platform.bookstore.example.com" not found
```

```bash
kubectl delete composition inferenceendpoint-beta
```

<!-- gate: output -->
```
composition.apiextensions.crossplane.io "inferenceendpoint-beta" deleted
```

```bash
kubectl delete -f functions.yaml -f xp-rbac.yaml
```

<!-- gate: output -->
```
deploymentruntimeconfig.pkg.crossplane.io "p11-15-restricted" deleted
function.pkg.crossplane.io "function-go-templating" deleted
function.pkg.crossplane.io "function-auto-ready" deleted
clusterrole.rbac.authorization.k8s.io "p11-15-crossplane-composes" deleted
clusterrolebinding.rbac.authorization.k8s.io "p11-15-crossplane-composes" deleted
```

```bash
helm uninstall crossplane -n p11-15-crossplane
```

<!-- gate: output -->
```
release "crossplane" uninstalled
```

```bash
kubectl -n p11-15-xp get deploy,svc,pdb,localqueue 2>&1 | head -3
```

<!-- gate: output -->
```
No resources found in p11-15-xp namespace.
```

Deleting an XRD needs a right that is easy to miss. With the RBAC manager off,
the Crossplane service account must be able to `deletecollection` the XR
resource. The events of an earlier run said `cannot deletecollection resource
"inferenceendpoints"` and the XRD and its CRD stayed behind. That run is not
in the recorded transcript, so this section quotes it only as a warning. The
[XRD docs][xrd] describe the XRD's own fields.

### Step 11: kro, the same API as a ResourceGraphDefinition

kro is a subproject of Kubernetes SIG Cloud Provider. A
ResourceGraphDefinition (RGD) declares an API the way an XRD does, and kro
creates the resources behind each instance. This section installs kro v0.10.0
and serves an `InferenceEndpoint` kind in its own group, so the two versions
do not collide. The [kro install docs][kroinst] give the install command. The
chart is pulled by version, and its OCI digest is compared with the pin in
this chapter before anything is installed. A mismatch stops the script before
`helm install`:

```bash
helm pull oci://registry.k8s.io/kro/charts/kro --version 0.10.0 -d . 2>&1 | grep Digest
```

<!-- gate: output -->
```
Digest: sha256:56561368ed4c574520e8bd6a677a2e6c66333fb90e759ff4f2f068341fe9956c

check: step 11: the pulled chart is the pinned digest: ok
```

The chart's RBAC has two modes, set by the value `rbac.mode`. The default,
`unrestricted`, gives kro full access to every resource. `aggregation` gives
it only what the ClusterRoles labelled
`rbac.kro.run/aggregate-to-controller: "true"` grant. This step uses
aggregation. Its ClusterRole for the endpoint rights has that label, and it
lists the same kinds as the Crossplane ClusterRole in step 3, under kro's own
API group. It is applied first:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-15-kro-composes
  labels:
    rbac.kro.run/aggregate-to-controller: "true"
rules:
  - apiGroups: [kro.bookstore.example.com]
    resources: [inferenceendpoints, inferenceendpoints/status]
    verbs: [get, list, watch, create, update, patch, delete, deletecollection]
  - apiGroups: [""]
    resources: [services]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["apps"]
    resources: [deployments]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: [""]
    resources: [serviceaccounts]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["policy"]
    resources: [poddisruptionbudgets]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["monitoring.coreos.com"]
    resources: [servicemonitors]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["gateway.networking.k8s.io"]
    resources: [httproutes]
    verbs: [get, list, watch, create, update, patch, delete]
  - apiGroups: ["kueue.x-k8s.io"]
    resources: [localqueues]
    verbs: [get, list, watch, create, update, patch, delete]
```

```bash
kubectl apply -f kro-rbac.yaml
```

<!-- gate: output -->
```
clusterrole.rbac.authorization.k8s.io/p11-15-kro-composes created
```

The chart is installed with a values file. It pins the controller image by its
index digest, sets `rbac.mode` to `aggregation`, and sets the container
security context, with an `emptyDir` for `/tmp`. The pod was admitted by the
`restricted` namespace, so the fields these values leave out came from the
chart's defaults. The RGD's own kind is `kro.run/v1alpha1`, and the chart's CRD
serves only that version:

```yaml
image:
  tag: v0.10.0@sha256:ec329ba111448553ca9f77f020c875a6348caa0382de79620414bb14a227395e
rbac:
  mode: aggregation
deployment:
  securityContext:
    runAsUser: 65532
    runAsGroup: 65532
    runAsNonRoot: true
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities: {drop: ["ALL"]}
  extraVolumes:
    - {name: tmp, emptyDir: {}}
  extraVolumeMounts:
    - {name: tmp, mountPath: /tmp}
  resources:
    requests: {cpu: 100m, memory: 128Mi}
    limits: {memory: 512Mi}
```

```bash
helm install kro kro-0.10.0.tgz -n p11-15-kro --wait --timeout 8m -f kro-values.yaml | grep -E '^(NAME|STATUS)'
```

<!-- gate: output -->
```
NAME: kro
NAMESPACE: p11-15-kro
STATUS: deployed
```

```bash
kubectl -n p11-15-kro get pods
```

<!-- gate: output -->
```
NAME                   READY   STATUS    RESTARTS   AGE
kro-5549698f7d-6qf6r   1/1     Running   0          14s
```

```bash
kubectl get crd resourcegraphdefinitions.kro.run -o jsonpath='{range .spec.versions[*]}{.name} served={.served}{"\n"}{end}'
```

<!-- gate: output -->
```
v1alpha1 served=true
```

The same three questions as in step 9, asked of kro's service account:

```bash
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-kro:kro
```

<!-- gate: output -->
```
no
```

```bash
kubectl auth can-i create deployments -n p11-15-kro-demo --as=system:serviceaccount:p11-15-kro:kro
```

<!-- gate: output -->
```
yes
```

```bash
kubectl auth can-i create nodes --as=system:serviceaccount:p11-15-kro:kro 2>/dev/null
```

<!-- gate: output -->
```
no
```

kro in aggregation mode cannot read Secrets cluster-wide. It can create
Deployments in its demo namespace, and it cannot create Nodes.

An RGD declares the new kind and its schema, then lists the resources kro
creates for each instance. The whole RGD follows. It is 142 lines, and most of
it is the seven resources. The schema types the spec fields with
SimpleSchema markers such as `required`, `default`, `minimum`, `maximum`,
`enum` and `pattern`. Its status fields are CEL expressions over the
resources, and kro checks them when the RGD is created. Each resource has an
`id` and a `template`, and may have a `readyWhen` and an `includeWhen`.
`readyWhen` decides when its resource counts as ready. In this lab's RGD, each
`readyWhen` refers only to its own resource. An earlier run rejected a
`readyWhen` that named `schema`, with the message `references unknown
identifiers: [schema]`. `includeWhen` is a list of CEL conditions, and a
resource is created only when all of them are true. That is how the CPU
endpoint gets no LocalQueue.

```yaml
apiVersion: kro.run/v1alpha1
kind: ResourceGraphDefinition
metadata:
  name: inferenceendpoints.kro.bookstore.example.com
spec:
  schema:
    apiVersion: v1alpha1
    group: kro.bookstore.example.com
    kind: InferenceEndpoint
    spec:
      model: string | required=true
      replicas: integer | default=1 minimum=1 maximum=3
      gpus: integer | default=0 minimum=0 maximum=2
    status:
      url: http://${service.metadata.name}.${service.metadata.namespace}.svc:8000
      availableReplicas: ${deployment.status.availableReplicas}
  resources:
    - id: serviceaccount
      template:
        apiVersion: v1
        kind: ServiceAccount
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        automountServiceAccountToken: false
    - id: deployment
      readyWhen:
        - ${deployment.status.availableReplicas == deployment.spec.replicas}
      template:
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
          labels:
            app.kubernetes.io/name: ${schema.metadata.name}
        spec:
          replicas: ${schema.spec.replicas}
          selector:
            matchLabels:
              app.kubernetes.io/name: ${schema.metadata.name}
          template:
            metadata:
              labels:
                app.kubernetes.io/name: ${schema.metadata.name}
            spec:
              serviceAccountName: ${serviceaccount.metadata.name}
              automountServiceAccountToken: false
              securityContext:
                runAsNonRoot: true
                runAsUser: 65532
                runAsGroup: 65532
                seccompProfile:
                  type: RuntimeDefault
              containers:
                - name: engine
                  image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
                  args:
                    - --model=${schema.spec.model}
                    - --port=8000
                    - --max-num-seqs=4
                  ports:
                    - {name: http, containerPort: 8000}
                  readinessProbe:
                    httpGet: {path: /health/ready, port: 8000}
                    periodSeconds: 2
                  resources:
                    requests: {cpu: 50m, memory: 64Mi}
                    limits: '${schema.spec.gpus > 0 ? {"memory": "128Mi", "nvidia.com/gpu": string(schema.spec.gpus)} : {"memory": "128Mi"}}'
                  securityContext:
                    allowPrivilegeEscalation: false
                    readOnlyRootFilesystem: true
                    capabilities: {drop: ["ALL"]}
                  volumeMounts:
                    - {name: tmp, mountPath: /tmp}
              volumes:
                - {name: tmp, emptyDir: {}}
    - id: service
      template:
        apiVersion: v1
        kind: Service
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
          labels:
            app.kubernetes.io/name: ${schema.metadata.name}
        spec:
          selector:
            app.kubernetes.io/name: ${schema.metadata.name}
          ports:
            - {name: http, port: 8000, targetPort: http}
    - id: pdb
      template:
        apiVersion: policy/v1
        kind: PodDisruptionBudget
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        spec:
          maxUnavailable: 1
          selector:
            matchLabels:
              app.kubernetes.io/name: ${schema.metadata.name}
    - id: servicemonitor
      template:
        apiVersion: monitoring.coreos.com/v1
        kind: ServiceMonitor
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        spec:
          selector:
            matchLabels:
              app.kubernetes.io/name: ${schema.metadata.name}
          endpoints:
            - {port: http, path: /metrics, interval: 15s}
    - id: httproute
      template:
        apiVersion: gateway.networking.k8s.io/v1
        kind: HTTPRoute
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        spec:
          parentRefs:
            - {name: inference, namespace: p11-15-gateway}
          rules:
            - matches:
                - path: {type: PathPrefix, value: "/${schema.metadata.namespace}/${schema.metadata.name}"}
              backendRefs:
                - {name: "${service.metadata.name}", port: 8000}
    - id: localqueue
      includeWhen:
        - ${schema.spec.gpus > 0}
      template:
        apiVersion: kueue.x-k8s.io/v1beta2
        kind: LocalQueue
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        spec:
          clusterQueue: p11-15-gpus
```

The Deployment in the graph carries the same baseline as the Crossplane
Composition's Deployment: its own ServiceAccount with no token, the numeric user and group,
`RuntimeDefault` seccomp, no privilege escalation, a read-only root filesystem
with an `emptyDir` for `/tmp`, dropped capabilities, and requests with a memory
limit. The `limits` line is a CEL conditional that adds `nvidia.com/gpu` only
when `gpus` is above 0.

The RGD is applied, and it reaches Active and Ready. The kind it declares is
served from the CRD that kro generates:

```bash
kubectl apply -f rgd.yaml
```

<!-- gate: output -->
```
resourcegraphdefinition.kro.run/inferenceendpoints.kro.bookstore.example.com created
```

```bash
kubectl get resourcegraphdefinitions
```

<!-- gate: output -->
```
NAME                                           APIVERSION   KIND                STATE    READY   AGE
inferenceendpoints.kro.bookstore.example.com   v1alpha1     InferenceEndpoint   Active   True    3s
```

```bash
kubectl get crd inferenceendpoints.kro.bookstore.example.com -o jsonpath='{range .spec.versions[*]}{.name} served={.served}{"\n"}{end}'
```

<!-- gate: output -->
```
v1alpha1 served=true
```

The next RGD is a deliberate action. The script copies the RGD and changes
three lines, the name, the kind, and a status expression that reads
`deployment.status.avilableReplicas`, a misspelling of a field that Deployment
status does not have. kro type-checks status expressions against the real
schemas when the RGD is created, not at run time. So the mistake shows on the
RGD, and the RGD never goes Active:

```diff
4c4
<   name: inferenceendpoints.kro.bookstore.example.com
---
>   name: typo.kro.bookstore.example.com
9c9
<     kind: InferenceEndpoint
---
>     kind: TypoEndpoint
16c16
<       availableReplicas: ${deployment.status.availableReplicas}
---
>       availableReplicas: ${deployment.status.avilableReplicas}
```

```bash
kubectl apply -f rgd-typo.yaml
```

<!-- gate: output -->
```
resourcegraphdefinition.kro.run/typo.kro.bookstore.example.com created
```

```bash
kubectl get resourcegraphdefinition typo.kro.bookstore.example.com -o jsonpath='{.status.state}{"\n"}{.status.conditions[?(@.type=="Ready")].message}{"\n"}'
```

<!-- gate: output -->
```
Inactive
failed to build instance status schema: failed to type-check status expression "deployment.status.avilableReplicas" at path "availableReplicas": ERROR: <input>:1:18: undefined field 'avilableReplicas'
 | deployment.status.avilableReplicas
 | .................^
```

```bash
kubectl delete resourcegraphdefinition typo.kro.bookstore.example.com --ignore-not-found
```

<!-- gate: output -->
```
resourcegraphdefinition.kro.run "typo.kro.bookstore.example.com" deleted
```

Two instances are created, one with a GPU and one for CPU. Both reach ACTIVE
and READY:

```yaml
apiVersion: kro.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-kro
  namespace: p11-15-kro-demo
spec:
  model: chat-sim
  gpus: 1
---
apiVersion: kro.bookstore.example.com/v1alpha1
kind: InferenceEndpoint
metadata:
  name: chat-kro-cpu
  namespace: p11-15-kro-demo
spec:
  model: chat-sim
```

```bash
kubectl apply -f kro-instances.yaml
```

<!-- gate: output -->
```
inferenceendpoint.kro.bookstore.example.com/chat-kro created
inferenceendpoint.kro.bookstore.example.com/chat-kro-cpu created
```

```bash
kubectl -n p11-15-kro-demo get inferenceendpoints.kro.bookstore.example.com
```

<!-- gate: output -->
```
NAME           STATE    READY   AGE
chat-kro       ACTIVE   True    2s
chat-kro-cpu   ACTIVE   True    2s
```

The instances' children are a Deployment, a ServiceAccount, a
PodDisruptionBudget, a ServiceMonitor, an HTTPRoute and a LocalQueue. Only the GPU endpoint has a
LocalQueue, because the CPU instance's `includeWhen` is false. Each endpoint
has a ServiceAccount named after it. The namespace's own `default`
ServiceAccount, which Kubernetes creates with the namespace, sits beside them,
and no endpoint Pod uses it. Rows that do not change the
point are marked `# ...`:

```bash
kubectl -n p11-15-kro-demo get deployments,serviceaccounts,poddisruptionbudgets,servicemonitors,httproutes,localqueues
```

<!-- gate: output -->
```
NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/chat-kro       1/1     1            1           3s
deployment.apps/chat-kro-cpu   1/1     1            1           2s

NAME                          AGE
serviceaccount/chat-kro       3s
serviceaccount/chat-kro-cpu   2s
serviceaccount/default        107s
# ...
NAME                                 CLUSTERQUEUE   PENDING WORKLOADS   ADMITTED WORKLOADS
localqueue.kueue.x-k8s.io/chat-kro   p11-15-gpus    0                   0
```

Each endpoint has a Service on port 8000. The GPU endpoint's status carries
its address and its available replicas:

```bash
kubectl -n p11-15-kro-demo get services -o custom-columns=NAME:.metadata.name,PORT:.spec.ports[0].port,TARGET:.spec.ports[0].targetPort
```

<!-- gate: output -->
```
NAME           PORT   TARGET
chat-kro       8000   http
chat-kro-cpu   8000   http
```

```bash
kubectl -n p11-15-kro-demo get inferenceendpoints.kro.bookstore.example.com chat-kro -o jsonpath='{.status.url} {.status.availableReplicas}{"\n"}'
```

<!-- gate: output -->
```
http://chat-kro.p11-15-kro-demo.svc:8000 1

check: step 11: includeWhen left the CPU endpoint without a LocalQueue: ok
```

### What alpha means for adopting kro

The [kro README][kroreadme] says that the API is at v1alpha1 and that the
project may introduce breaking changes. Read that as a statement about the API
surface. It is not a release schedule, and it changes what a pin is for.

v0.10.0 adds a Graph API, `graphs.kro.run`, and RGDs can run on it. The
[release notes][kro-rel] name KREP-024 for it and list an item named "RGD on Graph",
which they describe as unifying the composition engine, so the RGD path itself
moved onto the graph engine in this release: re-test your RGDs on every kro upgrade. The chart's
ClusterRole template gates the Graph kind behind the `GraphKind` feature gate
(`config.featureGates`, empty by default), so it is off in a default install,
and it says the RGD and instance path applies children under the controller's
own identity, which is why the `rbac.mode` check in this step matters. Step 11
used the RGD path and did not use or test the Graph API.

The lab checked the RGD path only. It did not check whether kro has an
equivalent of Crossplane's Usage, or of Composition revisions, so it does not
say that kro lacks either. Keep Crossplane where you need its versions, its
Composition revisions and its Usage. Adopt kro for the parts you have tested.

The posture that follows from this:

- Pin the chart and the controller image by digest. The chart digest is the
  one checked above, and the controller image
  `registry.k8s.io/kro/kro:v0.10.0` has index digest
  `sha256:ec329ba111448553ca9f77f020c875a6348caa0382de79620414bb14a227395e`.
- Keep every RGD in Git, and apply it from there, so a reviewer sees each
  change to the API before it reaches a cluster.
- Test each kro upgrade on a lab cluster first, in the order step 11 ran:
  pull and compare the chart, install it, check the RBAC, then apply the RGD
  and an instance. Step 7 tests a Composition change offline in the same
  spirit, with a render and a diff.
- Keep the Crossplane pins where you use its versions, its revisions and its
  Usage. Do not remove them because kro now serves a similar kind.

### Step 12: Score, a workload spec, and what it leaves out

Score is a workload spec, not a platform API. A short `score.yaml` says what
the workload runs and what it needs. A generator turns that file into
Kubernetes objects. This section uses score-k8s, the reference generator for
Kubernetes, at release 0.25.0 ([README][scorek8s]). The workload is the same
engine as the earlier steps, and its container is named `engine`. The Score file
sets the image by digest, the arguments, and requests with a memory limit. It
says nothing else about how the container runs.

```yaml
apiVersion: score.dev/v1b1
metadata:
  name: chat-score
containers:
  engine:
    image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
    args: ["--model=chat-sim", "--port=8000"]
    resources:
      requests: {cpu: 50m, memory: 64Mi}
      limits: {memory: 128Mi}
service:
  ports:
    http: {port: 8000, targetPort: 8000}
```

Initialise score-k8s and generate the manifests:

```bash
score-k8s init --no-sample 2>&1 | tail -1
```

<!-- gate: output -->
```text
INFO: Read more about the Score specification at https://docs.score.dev/docs/
```

```bash
score-k8s generate score.yaml --namespace p11-15-score 2>&1 | tail -1
```

<!-- gate: output -->
```text
INFO: Wrote manifests to 'manifests.yaml'
```

List the kinds, then count the security context lines:

```bash
grep -E '^kind:' manifests.yaml
```

<!-- gate: output -->
```text
kind: Service
kind: Deployment
```

```bash
echo "securityContext lines: $(grep -c securityContext manifests.yaml)"
```

<!-- gate: output -->
```text
securityContext lines: 0
```

The output is a Service and a Deployment, and neither has a security context.
Score does not add the [baseline](../01-core-workloads/01-pods.md#baseline)
on its own.

This next step is deliberate. It sends the output as it is to the API server,
with a server dry run. The manifests name the namespace `p11-15-score`, which
carries the `restricted` labels from step 2:

```bash
kubectl apply --dry-run=server -f manifests.yaml 2>&1 | cut -c1-230
```

<!-- gate: output -->
```text
service/chat-score created (server dry run)
Warning: would violate PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "engine" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "engine" must set securit
deployment.apps/chat-score created (server dry run)
```

The server accepts both objects and prints a PodSecurity warning for the
container `engine`. It accepts the Deployment because Pod Security admission
applies its `enforce` mode only to Pods, and applies `warn` and `audit` to
workload resources ([Pod Security admission][psa]). The Pods this Deployment
would make are the ones the `enforce` label refuses, and the dry run does not
create Pods, so the lab does not show that refusal. The command cuts each line
at 230 characters, so the warning ends partway through its capabilities part.

Writing the baseline into every Score file by hand repeats the work and lets
the copies drift. The platform team writes it once, in a patch template. The
score-k8s README names injecting security context restrictions as one use of
patch templates. A patch template is a Go template. It emits JSON patch
operations over the generated manifests, each a `set` or a `delete` with a
path and a value. The lab's template emits `set` operations for the baseline
on every Deployment, and it adds the `/tmp` volume that a read-only root
filesystem needs. It also gives each Deployment a ServiceAccount of its own.
A `set` with the path `-1` appends a new manifest to the list, and the lab uses
that to add the ServiceAccount, with no token mounted, beside the Deployment.
The namespace goes in the appended manifest by hand, because the `--namespace`
flag had already been applied to the generated manifests when the patch ran.

```text
{{ range $i, $m := .Manifests }}
{{ if eq $m.kind "Deployment" }}
- op: set
  path: {{ $i }}.spec.template.spec.serviceAccountName
  value: {{ $m.metadata.name }}
- op: set
  path: -1
  value:
    apiVersion: v1
    kind: ServiceAccount
    metadata: {name: {{ $m.metadata.name }}, namespace: {{ $m.metadata.namespace }}}
    automountServiceAccountToken: false
- op: set
  path: {{ $i }}.spec.template.spec.automountServiceAccountToken
  value: false
- op: set
  path: {{ $i }}.spec.template.spec.securityContext
  value: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
- op: set
  path: {{ $i }}.spec.template.spec.containers.0.securityContext
  value: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
- op: set
  path: {{ $i }}.spec.template.spec.containers.0.volumeMounts
  value: [{name: tmp, mountPath: /tmp}]
- op: set
  path: {{ $i }}.spec.template.spec.volumes
  value: [{name: tmp, emptyDir: {}}]
{{ end }}
{{ end }}
```

The spec file does not change between the two runs. Run `init` again with the
template, then generate and check the same way:

```bash
score-k8s init --no-sample --patch-templates baseline.tpl 2>&1 | tail -1
```

<!-- gate: output -->
```text
INFO: Read more about the Score specification at https://docs.score.dev/docs/
```

```bash
score-k8s generate score.yaml --namespace p11-15-score 2>&1 | tail -1
```

<!-- gate: output -->
```text
INFO: Wrote manifests to 'manifests.yaml'
```

```bash
echo "securityContext lines: $(grep -c securityContext manifests.yaml)"
```

<!-- gate: output -->
```text
securityContext lines: 2
```

```bash
kubectl apply --dry-run=server -f manifests.yaml 2>&1 | cut -c1-230
```

<!-- gate: output -->
```text
service/chat-score created (server dry run)
deployment.apps/chat-score created (server dry run)
serviceaccount/chat-score created (server dry run)
```

Two lines now carry a security context, and the dry run prints no warning. The
third object is the ServiceAccount the patch added.
The template did the work once, and the spec did not change. The count of 2 is
the pod-level and the container-level `securityContext` lines.

Score has a limit. It does not carry a PodDisruptionBudget, a ServiceMonitor,
a route or a queue. The `kind:` lines above show only a Service and a
Deployment, so none of those came from the spec. They stay with the platform
API, which sets them once for every workload that asks for them.

### Steps 13 and 14: the footprint and the clean up

Step 13 prints the footprint, and the figures are in the lab header. Step 14
removes what the run made. It deletes the two kro endpoints, the kro graph
definition and three namespaces. An exit trap in the script removes the rest:
the Helm releases for Crossplane, kro and Kueue, the ClusterQueue and the
ResourceFlavor, the two ClusterRoles and the fake GPU on the node, and the
remaining namespaces, and the two named Crossplane Functions, the
DeploymentRuntimeConfig and the Usages in `p11-15-xp`. The trap does not remove the Gateway API, ServiceMonitor,
Kueue, Crossplane and kro CRDs. A kind cluster that you keep still holds them,
so delete the kind cluster when you are done.

```bash
kubectl -n p11-15-kro-demo delete inferenceendpoints.kro.bookstore.example.com --all --timeout=180s
```

<!-- gate: output -->
```text
inferenceendpoint.kro.bookstore.example.com "chat-kro" deleted from p11-15-kro-demo namespace
inferenceendpoint.kro.bookstore.example.com "chat-kro-cpu" deleted from p11-15-kro-demo namespace
```

```bash
kubectl delete resourcegraphdefinition inferenceendpoints.kro.bookstore.example.com --timeout=120s
```

<!-- gate: output -->
```text
resourcegraphdefinition.kro.run "inferenceendpoints.kro.bookstore.example.com" deleted
```

The namespaces go last. `--wait=false` returns before they are gone:

```bash
kubectl delete ns p11-15-xp p11-15-kro-demo p11-15-score --wait=false
```

<!-- gate: output -->
```text
namespace "p11-15-xp" deleted
namespace "p11-15-kro-demo" deleted
namespace "p11-15-score" deleted

failed checks: 0
```

The last line is the lab's count of failed checks. This run printed `0`. The
exit status of the script only says that it reached its end, so read the
transcript to see each step.

## Cited, not run

The recorded steps end above. The items below came up in the design. The lab
did not run them, so each has a source and no output here.

- **Kratix Promises.** Kratix is an open-source platform framework from
  Syntasso, under Apache-2.0. A Promise is the contract between the platform
  team and the application teams, with a self-service API and workflows
  ([docs][kratix]). It is a third API layer with its own workflow runner, so
  the lab does not install it.
- **Crossplane v2.5 alpha features.** Three alpha flags, each off by default
  ([release notes][v250]), and the install sets none of them.
  `--enable-composition-revision-gc` turns on revision garbage collection,
  which uses `spec.unusedRevisionHistoryLimit` (default 1).
  `--enable-pipeline-oci-references` lets a pipeline step name a function by
  OCI reference. `--enable-function-controlled-deletion` adds
  `spec.deletionPolicy` with the values Background, Foreground and Pipeline.
  Garbage collection is also described in the [composition revisions
  docs][rev].
- **provider-kubernetes Objects.** In Crossplane v2 a Composition can compose
  built-in kinds without a provider. Chapter [11.10][c1110] runs the provider
  form. The newest provider release is v1.5.0, published 2026-12-15
  ([releases][pkrel]).
- **A breaking XRD change.** Each XRD version can add optional fields but
  cannot change existing ones. A breaking change needs a conversion webhook,
  and Crossplane recommends a new XRD for it ([XRD page][xrd], [CRD
  versioning][crdver]). The lab's second version only added a field.
- **kro Graph API and versioning.** kro v0.10.0 adds a Graph API under
  `graphs.kro.run` ([release notes][kro-rel]). The kro API is still v1alpha1,
  and the project says "we may introduce breaking changes"
  ([README][kroreadme]).
- **Crossplane minor-version upgrades.** The rule is to "upgrade sequentially
  through one minor version at a time" ([release notes][v250], [upgrade
  guide][upg]).
- **Label-selected revisions.** A request can pick its Composition revision
  with `spec.crossplane.compositionRevisionSelector.matchLabels`. The docs use
  a `channel` label as the example ([docs][rev]).
- **Allow rules for scrape and route.** The two endpoint namespaces are
  default-deny with no allow rule, and no request was sent to an endpoint. A
  real expansion adds an allow rule for Prometheus to scrape the Pod and one
  for the Gateway to route to it.
- **Who may choose the Composition.** `enforcedCompositionRef`,
  `defaultCompositionRef` and `defaultCompositionUpdatePolicy` on the XRD fix
  or default the Composition ([XRD page][xrd]). The page does not say they stop
  a team pinning a revision itself, so that needs RBAC on the request or a
  ValidatingAdmissionPolicy on the XR type. The lab ran none of them, and the
  v2 field path of the XRD settings is not checked.
- **A real Gateway.** Routing through a Gateway is outside this chapter. The
  Gateway API release this guide pins is v1.7.0 ([release][gwrel]). The lab's
  HTTPRoute points at a Gateway that does not exist, and [12.15][c1215] covers
  routing.

## How it works under the hood

Crossplane and kro both turn one request into several objects, and both keep
their state in the API server. The XRD, the Composition, its revisions, the
request and the objects it composes are ordinary Kubernetes objects. You can
read every decision the system made with `kubectl get`, and an etcd backup
holds the whole platform. Nothing important lives only in a controller's
memory.

### Crossplane: from an XRD to a CRD

An XRD (CompositeResourceDefinition) is a definition, not a workload. When it
is applied, Crossplane creates a CRD for the composite resource (XR) kind with
the versions the XRD lists. Step 5 shows the generated CRD with two versions:
`v1alpha1` served and not stored, `v1beta1` served and stored.

A version is usable only when it is both served and referenceable, and only
one version can be referenceable at a time. The name and the group of an XRD
cannot change once it exists. Each version's schema may not change an existing
field. New optional fields are allowed, and a breaking change needs a
conversion webhook or a new XRD. The [XRD page][xrd] has the rules in full.

One caveat catches people. The XRD page says: "Changing or expanding the XRD
schema requires restarting the Crossplane pod to take effect." Until the pod
restarts, a schema change can look applied and still do nothing. Step 5 applies
the second version and then restarts the pod with `kubectl rollout restart`,
and waits for the rollout.

### Crossplane: the reconciler and the function pipeline

A Composition in pipeline mode is a list of steps, and each step names a
function. The [Compositions page][comp] describes the run. Crossplane captures
the observed state once, before the pipeline starts, so every function sees the
same snapshot. It calls the functions in the order they appear, passes each one
the desired state that the earlier steps accumulated, and applies the final
desired state with server-side apply after the last step. Each function adds
the resources it wants and passes on the rest.

Readiness is a claim a function makes, not something Crossplane works out on
its own. The [function-go-templating README][fgt] uses the annotation
`gotemplating.fn.crossplane.io/ready: "True"` on a rendered resource to mark
it ready. The [function-auto-ready README][far] checks Deployment, StatefulSet,
Service and a short list of core kinds, and it needs a `Ready=True` condition
for every other kind, including PodDisruptionBudget. A function that marks a
resource ready too early makes the XR ready too early, so the function version
is part of the platform's review.

Step 4 lists the seven children of `chat-alpha` by the label
`crossplane.io/composite`, which ties each composed resource to its XR. Step 9
walks that tree with `crossplane resource trace`. For the request that the
quota refused, the trace reports the rollup and nothing more: "Unready
resources: deployment". The cause sits on the Deployment.

### Crossplane: a revision for every edit

Each edit to a Composition creates a CompositionRevision with the next number.
Label and annotation edits create one too. An XR records the revision it uses
in `spec.crossplane.compositionRevisionRef`, and its
`spec.crossplane.compositionUpdatePolicy` decides whether Crossplane moves it.
`Automatic` moves the XR to the newest revision. `Manual` leaves it where it is
until someone changes the reference. Step 6 made two revisions and held one
request on the first. Revision garbage collection is an alpha flag in
Crossplane 2.5, off by default, so old revisions stay until you turn it on. The
revisions are the record of which Composition a request used, and you should
keep them for that.

### Crossplane: Usage is a webhook plus a label

A Usage (`protection.crossplane.io/v1beta1`) says that another object depends
on a resource. It has two parts. The webhook
`nousages.protection.crossplane.io` refuses a delete of the target while a
Usage points at it. The target gets the label `crossplane.io/in-use=true`. The
refusal in step 8 names the Usage and its reason, so the person who sees the
error knows whom to ask. The Usage covers resources in its own namespace unless
its `of` block sets another one. The chart turns Usage support on by default
and exposes its webhook failure policy as `webhooks.usage.failurePolicy`, with
the values `Fail` or `Ignore`.

### kro: from a ResourceGraphDefinition to a CRD

A ResourceGraphDefinition (RGD) in `kro.run/v1alpha1` holds a schema for a new
kind and a list of resources. kro generates the CRD for the schema, and the
instances are ordinary objects of that kind. kro validates the RGD when you
apply it. It type-checks every CEL expression against the real schemas of the
resources, not at run time. Step 11 applied a deliberate typo, a field called
`avilableReplicas`, and the RGD stayed Inactive with a Ready condition that
named the bad field.

kro works out the order of operations from the dependencies the resources
declare ([README][kroreadme]). In the lab's RGD the references are CEL
expressions such as `${service.metadata.name}`. `readyWhen` holds a resource
as not ready until its expressions are true, and `includeWhen` decides whether
a resource exists at all. In step 11 the CPU endpoint's `includeWhen` left it
without a LocalQueue, while the GPU endpoint kept one. An earlier run also
failed with `references unknown identifiers: [schema]` when `readyWhen` named
the instance itself, so a `readyWhen` has to use the resources.

The kro instances carry the labels `kro.run/owned` and
`kro.run/resource-graph-definition-name`, plus applyset annotations, and the
annotation `kro.run/reconcile: suspended` pauses reconciliation of an
instance, which is useful during an incident (the [instances page][kroinst2]).
The lab did not use the suspend annotation.

### All state is an API object

Neither system keeps a private database. The revisions record which
Composition a request used (step 6). The Usage records who depends on what
(step 8). The RGD status records why an RGD is Inactive (step 11). Review,
backup and audit treat these objects as data, and an operator can answer
"what changed, and when" from the API server alone.

## Production notes

> **In production: who may edit Compositions.** A Composition decides what
> every request in its scope gets, so an edit has the blast radius of a
> platform change. Limit create and update rights on Compositions and XRDs to
> the platform team, and review each change in a pull request. Render the
> Composition in CI with `crossplane composition render` and diff the output
> against a committed golden file, as step 7 does. A diff that changes a
> workload fails the check, and a reviewer reads the change before the golden
> file is updated. The revision fields on a request (`compositionRef`,
> `compositionRevisionRef` and `compositionUpdatePolicy`) are writable by
> whoever can write the request. `enforcedCompositionRef` on the XRD fixes the
> Composition, but the [XRD page][xrd] does not say it stops a request pinning
> an old revision, so hold that choice with RBAC that withholds write access to
> the request or a ValidatingAdmissionPolicy on the XR type, and check the v2
> field path of the XRD setting first. The lab ran none of these.

> **In production: upgrade one minor at a time, and pin functions by digest.**
> Upgrade Crossplane one minor version at a time. The v2.5.0 release notes
> say to go sequentially, and they reserve `status.crossplane` on modern XRs,
> so an XRD that already uses that field must move it first. Pin each function
> in the `tag@sha256` form, and take the digest from the registry, not from a
> tag. A new digest is new code that writes into every request, so bump it in a
> reviewed change the same way as the core chart.

> **In production: one Composition per referenceable version, created before
> you flip.** A Composition names one version in `compositeTypeRef`, and a
> request matches it only while that version is the XRD's referenceable one.
> Create the next Composition before you flip `referenceable`, repoint the
> requests right after, then delete the old one. Step 5 did it in the other
> order: the request on the old Composition went `Synced=False` once the
> XRD flipped, and it was repointed and the old Composition deleted
> afterwards. Two live Compositions for one version make the choice a question
> of which name a request happens to carry, and nobody reviews that.

> **In production: keep the composing ClusterRole narrow.** The lab turned off
> the RBAC manager, so Crossplane may compose only the kinds that a ClusterRole
> you wrote grants. That ClusterRole should list the kinds the Compositions
> create and nothing else. The lab binds it to the service account, and the
> documented alternative is the label
> `rbac.crossplane.io/aggregate-to-crossplane: "true"`. Review the chart's own
> ClusterRole as well. Step 9 showed that the Crossplane service account can
> `get secrets -A`, which reads every Secret in the cluster. Narrow that right
> first and say so in the review.

> **In production: choose the Usage webhook failure policy before you need
> it.** On a managed cluster, decide `webhooks.usage.failurePolicy` in advance.
> The chart default is `Fail`, and the value is one setting for the whole
> `crossplane-no-usages` webhook. With `Fail`, a delete is refused while the
> webhook cannot answer. The chart's comment says the webhook has wildcard
> rules, so an outage of the Crossplane pods can refuse deletes well beyond the
> protected objects. Read the webhook's rules on your cluster to see how far
> (`kubectl get validatingwebhookconfiguration crossplane-no-usages -o yaml`);
> the lab did not. With `Ignore`, a delete goes through while the webhook is
> down, so the protection is only as good as the webhook's uptime, and the
> chart names `Ignore` for managed offerings that reject `Fail`-policy
> wildcard webhooks, such as AKS cluster stop. Test the chosen value in a drill
> on a non-production cluster.

> **In production: a GPU quota per team namespace.** Give each team namespace
> its own GPU quota. Step 9 found a request refused by the `gpus` quota, and
> the Deployment's ReplicaFailure message named the quota, so the refusal was
> readable. Without a quota, one team's request can use the whole GPU pool.

> **In production: leave metering to the gateway.** This API does not meter an
> endpoint. Metering is a gateway concern, and [chapter 12.18][c1218] covers
> it. A later version of the API could point an endpoint at a budget there.

> **In production: adopt kro as alpha.** kro's API is `v1alpha1`, and the
> project says it may introduce breaking changes. Pin the chart version and
> its digest, install it with `rbac.mode` set to `aggregation`, keep each RGD
> in Git, and test each upgrade on a lab cluster first. Step 10 removed
> Crossplane so that step 11 could measure kro alone, and the same habit of
> one controller at a time suits an upgrade test.

## Quick Reference

Every command here is one the lab ran, in its secure form, or the same command
without the lab's output handling. Replace the lab's names with your own.

### Render a Composition offline

```bash
crossplane composition render render-xr.yaml render-composition.yaml render-functions.yaml --timeout=5m > golden.yaml
```

Render the candidate the same way, then run `diff golden.yaml candidate.yaml`.
A `diff` exit status of 1 fails the check.

### Trace an XR, then read the cause on the composed object

```bash
crossplane resource trace inferenceendpoint.v1beta1.platform.bookstore.example.com/chat-big -n p11-15-xp
kubectl -n p11-15-xp get deploy chat-big -o jsonpath='{.status.conditions[?(@.type=="ReplicaFailure")].message}{"\n"}'
```

### List the revisions of a Composition

Replace the name with the Composition you want.

```bash
kubectl get compositionrevisions -l crossplane.io/composition-name=inferenceendpoint-beta
```

### Pin a Manual request to a revision

```bash
kubectl -n p11-15-xp patch inferenceendpoints.v1beta1.platform.bookstore.example.com chat-beta --type=merge -p '{"spec":{"crossplane":{"compositionRevisionRef":{"name":"inferenceendpoint-beta-bdc2161"}}}}'
```

### Ask the API server what a controller may do

Ask about the verbs you need and about the ones you must not have.

```bash
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-crossplane:crossplane
kubectl auth can-i create deployments -n p11-15-xp --as=system:serviceaccount:p11-15-crossplane:crossplane
kubectl auth can-i get secrets -A --as=system:serviceaccount:p11-15-kro:kro
kubectl auth can-i create nodes --as=system:serviceaccount:p11-15-kro:kro
```

### Pull the kro chart and check its digest

```bash
helm pull oci://registry.k8s.io/kro/charts/kro --version 0.10.0 -d .
```

Compare the digest that `helm pull` prints with the one in your review record
before you install the chart.

### Skeleton XRD, v2, Namespaced

The XRD holds no pod, so the baseline is carried by the composed workload,
which the next fragment shows.

```yaml
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: inferenceendpoints.platform.bookstore.example.com
spec:
  group: platform.bookstore.example.com
  names:
    kind: InferenceEndpoint
    plural: inferenceendpoints
  scope: Namespaced
  versions:
    - name: v1beta1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              required: [model]
              properties:
                model: {type: string, maxLength: 63}
                replicas: {type: integer, minimum: 1, maximum: 3, default: 1}
```

### Skeleton RGD resource, with the baseline on the Deployment

This is a fragment: the `deployment` entry of an RGD's `spec.resources`, as the
lab wrote it. The UID and GID are the ones the image runs as, and the image is
pinned by digest (`llm-d-inference-sim` v1.1.0).

```yaml
spec:
  resources:
    - id: deployment
      readyWhen:
        - ${deployment.status.availableReplicas == deployment.spec.replicas}
      template:
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: ${schema.metadata.name}
          namespace: ${schema.metadata.namespace}
        spec:
          replicas: ${schema.spec.replicas}
          selector:
            matchLabels:
              app.kubernetes.io/name: ${schema.metadata.name}
          template:
            metadata:
              labels:
                app.kubernetes.io/name: ${schema.metadata.name}
            spec:
              serviceAccountName: ${serviceaccount.metadata.name}
              automountServiceAccountToken: false
              securityContext:
                runAsNonRoot: true
                runAsUser: 65532
                runAsGroup: 65532
                seccompProfile:
                  type: RuntimeDefault
              containers:
                - name: engine
                  image: ghcr.io/llm-d/llm-d-inference-sim@sha256:d7d53cae99338eee030d79dd511ad1874916e0700d14b9860c39c7dfe7c7f617
                  resources:
                    requests: {cpu: 50m, memory: 64Mi}
                    limits: {memory: 128Mi}
                  securityContext:
                    allowPrivilegeEscalation: false
                    readOnlyRootFilesystem: true
                    capabilities: {drop: ["ALL"]}
                  volumeMounts:
                    - {name: tmp, mountPath: /tmp}
              volumes:
                - {name: tmp, emptyDir: {}}
```

### Checklist

- [ ] Compositions and XRDs change through a reviewed pull request, and the
  render is diffed in CI.
- [ ] Every XR's update policy is known, and each Manual request is listed
  with its pinned revision.
- [ ] Each function is pinned by digest, and Crossplane moves one minor
  version at a time.
- [ ] The composing ClusterRole lists only the kinds the Compositions create,
  and the Secrets rights are reviewed.
- [ ] Every delete-protected object has a Usage, and the webhook failure
  policy is chosen and tested.
- [ ] Each team namespace has a GPU quota.
- [ ] Every workload a Composition or an RGD emits carries the baseline.
- [ ] kro runs with `rbac.mode` set to `aggregation`, and its chart version
  and digest are pinned.

## Test your understanding

1. **Why can't the `compositeTypeRef` of an existing Composition be edited,
   and what do you do instead?**
    <details><summary>Show answer</summary>

    The field is immutable. The API server refused the edit in step 5. Instead,
    create a new Composition whose `compositeTypeRef` names the new XRD version,
    point the requests at it through `spec.crossplane.compositionRef`, and
    delete the old Composition once nothing uses it.

    </details>

2. **A request is held on revision 1. Which policy holds it, and how do you
   pin it?**
    <details><summary>Show answer</summary>

    The `Manual` update policy holds it. An `Automatic` request would have moved
    to the newest revision. To pin it, patch
    `spec.crossplane.compositionRevisionRef.name` to the revision you want, as
    step 6 does. The Deployment then takes that revision's arguments.

    </details>

3. **What does a `diff` exit status of 1 mean in the render check?**
    <details><summary>Show answer</summary>

    The candidate render differs from the committed golden file. Step 7 changed
    one rendered argument from `--max-num-seqs=8` to `--max-num-seqs=16`. In CI
    that fails the pull request, and a reviewer decides whether the change is
    correct before the golden file is updated.

    </details>

4. **The trace says only "Unready resources: deployment". Why, and where is
   the cause?**
    <details><summary>Show answer</summary>

    The trace reports the rollup of the composed tree. It says which child is
    not ready, not why. The cause is on the Deployment's ReplicaFailure
    condition, which in step 9 named the GPU quota that refused the pod. Read
    that condition with the `kubectl` command in the Quick Reference.

    </details>

5. **What does a Usage block, and what does it not?**
    <details><summary>Show answer</summary>

    A Usage makes the webhook refuse a delete of the target while the Usage
    exists. It does not stop other changes to the target. Anyone who can delete
    the Usage can remove the block, which step 8 did after the refused delete,
    so the Usage's own RBAC matters. And the block holds only as far as the
    webhook is reachable, which depends on its failure policy.

    </details>

6. **Why is the RBAC manager off in the lab, and what does the chart
   ClusterRole still grant?**
    <details><summary>Show answer</summary>

    Without the RBAC manager, Crossplane may compose only the kinds you grant
    yourself, through a ClusterRole of your own. That is the point of the lab.
    The chart's own ClusterRole still grants rights the composing controller
    does not need, and step 9 showed that the Crossplane service account can
    `get secrets -A`. Review that grant, and narrow it first.

    </details>

7. **Why is kro's default `rbac.mode` a risk?**
    <details><summary>Show answer</summary>

    The default is `unrestricted`, which gives kro full access to all resources
    cluster-wide. A bad RGD, or a compromised kro pod, then reaches Secrets and
    every other kind. In `aggregation` mode, step 11 showed that kro cannot
    `get secrets -A`. Set the mode explicitly rather than trusting the default.

    </details>

8. **What happens to Score output in a `restricted` namespace, and where does
   the baseline belong?**
    <details><summary>Show answer</summary>

    `restricted` checks `runAsNonRoot`, the seccomp profile,
    `allowPrivilegeEscalation: false` and dropped capabilities. A plain Score
    workload sets none of them. Step 12 shows the API server accepting the
    Deployment with a warning, because Pod Security admission enforces on Pods
    and only warns on workload resources, so the Pods it makes would be
    refused. The baseline belongs in the platform's layer, not in each team's
    Score file. A score-k8s patch template adds the security context to every
    generated manifest, as its README describes, and the dry run then prints no
    warning.

    </details>

9. **When does an operator beat a composition?**
    <details><summary>Show answer</summary>

    An operator wins when the reconciliation is imperative: when the logic
    branches on the results of calls to an API that a template cannot express.
    A composition wins when the output is a set of known kinds that can be
    written as a pipeline of templates and functions. The trade-off is laid out
    in [chapter 13.02][c1302], and the operator side is in
    [chapter 11.02][c1102].

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Controller* (ch.27) & *Operator*
  (ch.28)**: the reconcile loop that both Crossplane and kro follow, and the
  pattern this chapter applies to a platform's self-service APIs.
- Crossplane docs: [composite resource definitions][xrd], [compositions][comp],
  [composition revisions][rev], [usages][usage], [the command
  reference][cli], and [the upgrade guide][upg].
- Crossplane releases: [v2.5.0][v250] and [the CLI releases][clirel].
- kro: [installation][kroinst], [the repository][krorepo], its
  [README at v0.10.0][kroreadme], and [the RGD schema page][krosch].
- Score: [the documentation][scoredocs] and [the score-k8s README][scorek8s].
- Kratix: [the documentation][kratix].
- CNCF Platforms White Paper, on a platform as "a foundation of self-service
  APIs, tools, services, knowledge and support": [the paper][cncf].
- Kubernetes, [versioning CustomResourceDefinitions][crdver], which explains
  why a schema change in one version must not break another.
- Kubernetes, [advertise extended resources on a node][ext]: the lab used it
  to advertise the fake GPUs that the quota counted.
- Function READMEs: [function-go-templating][fgt] and
  [function-auto-ready][far].
- Earlier chapters: [11.10, platform engineering][c1110],
  [05.07, admission control and policy as code][c0507], and
  [05.09, running security on a platform team][c0509].

[c0101]: ../01-core-workloads/01-pods.md#baseline
[c0502]: ../05-security/02-pod-security.md
[c0507]: ../05-security/07-admission-control-and-policy-as-code.md
[c0509]: ../05-security/09-running-security-on-a-platform-team.md
[c1102]: 02-operator-development.md
[c1110]: 10-platform-engineering.md
[c1113]: 13-crd-validation-versions-and-storage-migration.md
[c1114]: 14-controller-engineering-and-testing.md
[c1206]: ../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md
[c1208]: ../12-kubernetes-for-machine-learning/08-ml-platform-cost-and-mlops.md
[c1213]: ../12-kubernetes-for-machine-learning/13-operating-an-inference-engine.md
[c1215]: ../12-kubernetes-for-machine-learning/15-inference-routing-and-multi-host-serving.md
[c1216]: ../12-kubernetes-for-machine-learning/16-sharing-a-gpu-fleet.md
[c1218]: ../12-kubernetes-for-machine-learning/18-releasing-and-metering-an-llm-service.md
[c1220]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md
[c1302]: ../13-grand-capstone-bookstore-platform/02-tenancy-and-crossplane-onboarding.md
[lab-script]: ../examples/security-lab/labs/11-15.sh
[lab-evidence]: ../examples/security-lab/evidence/11-15.txt
[kind-config]: ../examples/security-lab/kind/cluster-restricted-default.yaml
[run-url]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50452000387
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[psa]: https://kubernetes.io/docs/concepts/security/pod-security-admission/
[crdver]: https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/
[ext]: https://kubernetes.io/docs/tasks/administer-cluster/extended-resource-node/
[xrd]: https://docs.crossplane.io/latest/composition/composite-resource-definitions/
[netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[xptsh]: https://docs.crossplane.io/latest/guides/troubleshoot-crossplane/
[comp]: https://docs.crossplane.io/latest/composition/compositions/
[rev]: https://docs.crossplane.io/latest/composition/composition-revisions/
[usage]: https://docs.crossplane.io/latest/managed-resources/usages/
[cli]: https://docs.crossplane.io/cli/latest/command-reference/
[upg]: https://docs.crossplane.io/latest/guides/upgrade-crossplane/
[xpnew]: https://docs.crossplane.io/v2.0/whats-new/
[v250]: https://github.com/crossplane/crossplane/releases/tag/v2.5.0
[clirel]: https://github.com/crossplane/cli/releases
[pkrel]: https://github.com/crossplane-contrib/provider-kubernetes/releases
[fgt]: https://github.com/crossplane-contrib/function-go-templating/blob/v0.13.3/README.md
[far]: https://github.com/crossplane-contrib/function-auto-ready/blob/v0.7.5/README.md
[kroinst]: https://kro.run/docs/getting-started/Installation
[krorepo]: https://github.com/kubernetes-sigs/kro
[kroreadme]: https://github.com/kubernetes-sigs/kro/blob/v0.10.0/README.md
[krosch]: https://github.com/kubernetes-sigs/kro/blob/v0.10.0/website/docs/docs/concepts/rgd/02-schema.md
[kroinst2]: https://github.com/kubernetes-sigs/kro/blob/v0.10.0/website/docs/docs/concepts/rgd/06-instances.md
[kro-rel]: https://github.com/kubernetes-sigs/kro/releases/tag/v0.10.0
[scorecncf]: https://www.cncf.io/projects/score/
[scoredocs]: https://docs.score.dev/
[scorek8s]: https://github.com/score-spec/score-k8s/blob/0.25.0/README.md
[kratix]: https://docs.kratix.io/
[cncf]: https://tag-app-delivery.cncf.io/whitepapers/platforms/
[gwrel]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0
