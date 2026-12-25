# Threat modelling as a method

> A threat model written the way the Threat Modeling Manifesto asks: a diagram
> with named elements, a STRIDE pass over each element, an attack tree for the
> asset that matters most, a rating a second reader can reproduce, and a model
> in code that a diff check holds to its document. The lab builds one for a
> new reviews service and checks the Bookstore's against its document.

**Estimated time:** ~35 min read · ~25 min hands-on (the script takes under a
minute; the cited run's job took 25 s)

**Tier:** A, run on a GitHub Actions runner with no cluster. Run the lab only
on machines and repositories you own.

**Prerequisites:** [Part 00 ch.08][ch0008] (the Bookstore model and its four
items) · [Part 05 ch.09][ch0509] (the reread triggers) ·
[Part 05 ch.01][ch0501] (least-privilege RBAC, for the attack tree) ·
[Part 05 ch.04][ch0504] (secrets and data stores)

**You'll know after this:**

- name the data flow diagram (DFD) element types in the Bookstore diagram and
  say which STRIDE letters apply to each
- map the Manifesto's four questions onto the four items in 00.08, and say
  which question the guide had no step for
- write an AND/OR attack tree for "read the payment credentials" and name the
  control that closes the most paths
- rate a threat as likelihood x impact, say what CVSS v4.0 base and
  environmental scores add, and say why this guide does not use DREAD
- tag an asset with confidentiality, integrity and availability on three levels
- diff a model kept in code against THREAT-MODEL.md, and fail a diff that
  fires a reread trigger and leaves the model alone

<!-- tags: devsecops, threat-model, dfd, stride, attack-trees, cvss, pytm, model-as-code -->

## Why this exists

[Part 00 ch.08][ch0008] draws the Bookstore as a flowchart and reasons about it
with STRIDE. It never calls that drawing a data flow diagram, and before this
chapter the words "data flow diagram" and "external entity" appeared nowhere in
the guide. Nothing in the guide ranks what STRIDE produces. Nothing checks that
the model still matches the system after the next change.

A reader who must model a new service therefore has the Bookstore's finished
model and no method: no vocabulary for the diagram, no way to order the
findings, and no test that the model is still true. This chapter fills those
gaps. Part 18 owns the practice, and Part 05 owns the mechanism and the attack on
the cluster. The reread triggers are listed in
[Part 05 ch.09][ch0509-habit], so this chapter uses them and does not repeat
them.

## Mental model

The [Threat Modeling Manifesto][manifesto] defines the practice in one
sentence:

> Threat modeling is analyzing representations of a system to highlight
> concerns about security and privacy characteristics.

It frames the work as four questions, and the [OWASP Threat Modeling Cheat
Sheet][owasp-cs] lists the same four: "What are we working on? What can go
wrong? What are we going to do about it? Did we do a good enough job?" Part 00
ch.08 asks four things of its own: assets, actors, trust boundaries and entry
points. They line up like this.

| Manifesto question | 00.08 gives | This chapter adds |
|---|---|---|
| 1. Working on | The four items | A DFD |
| 2. What can go wrong | STRIDE table | Per element, trees |
| 3. What we do about it | Control column | Ratings that order |
| 4. Good enough job | Nothing | Triggers, diff, 2nd reader |

Question 4 is the gap. 00.08 stops once each threat has a control. It does not
say when the model has gone wrong, or whether two people would rate the same
threat the same way. This chapter answers it three ways: the reread triggers
of 05.09, a diff of the model against THREAT-MODEL.md, and a second reader who
must reproduce a rating.

A model is a decision someone can argue with. 00.08 says the same of an open
row. Every part of this chapter serves that: write the reason beside each
number, so a reader who disagrees argues with the reason and not the total.

The chapter runs in this order: the diagram and its vocabulary, STRIDE over the
diagram, the attack tree for the asset that matters most, the rating, a
procedure for a new service, and a lab that does it in code.

## Threats and controls

Only threats specific to threat modelling appear here. Each is a way the model
quietly stops being useful.

| Threat | Control taught here | Deeper |
|---|---|---|
| The model goes stale | Diff fires a reread trigger | [05.09][ch0509-habit], lab part 6 |
| Model and document drift | ID diff in CI | Lab part 5 |
| A control is asserted, unchecked | Gates and review check it | [05.07][ch0507], [05.09][ch0509] |
| A rating nobody can redo | Likelihood x impact, CVSS | Lab part 4 |
| One asset, many controls | Attack tree gives an order | Lab part 3 |
| The pipeline is not modelled | Model it | [18.08](08-the-pipeline-as-a-target.md) |

The third row needs care. In the lab, seven control flags took the findings
from 171 to 146, and the model cannot say whether any control exists. What
checks it is code review, the admission gates of [05.07][ch0507] and the
checklist in 05.09.

## The diagram is a data flow diagram

Threat modelling starts from a picture of the system. The OWASP cheat sheet
says the system model should show trust boundaries, data flows, data stores,
processes and the external entities ([OWASP cheat sheet][owasp-cs]). Those are
the element types of a data flow diagram (DFD), and they are the only ones this
chapter uses. The lab builds its models with [pytm][pytm], an OWASP project
that describes a system as Python objects, and maps them like this.

| DFD element | pytm class | In the reviews model |
|---|---|---|
| External entity | `Actor` | Reader, Moderator |
| Process | `Server` | Gateway, reviews-api, orders |
| Data store | `Datastore` | reviews-db |
| Data flow | `Dataflow` | Each arrow |
| Trust boundary | `Boundary` | The Internet, each namespace |

The same five types cover the Bookstore. Relabelled by type, the diagram in
00.08 shows R1 to R3 as external entities, the Gateway, the workloads, the API
server, the kubelet and the node kernel as processes, and etcd as a data
store. Each arrow is a data flow.

One difference needs care. A trust boundary in the guide (TB1 to TB10) is a
crossing: a flow that goes from one side of a line to the other. pytm draws a
boundary as a region around the elements inside it. So the lab names one flow
for each crossing, such as `TB1 Internet to the Gateway`, and the flow carries
the TB number. [THREAT-MODEL.md][tm-md] lists the ten crossings, and this
chapter does not copy that list.

The reviews service is the model the lab builds first. It has two external
entities, three processes, one data store, five flows and three boundaries.
The drawing below was written by hand from those counts and the flow names. It
is not output from the run, and Mermaid calls it a flowchart, but the shapes
follow the DFD types above.

```mermaid
flowchart LR
  subgraph internet["Internet"]
    reader(["Reader"])
    moderator(["Moderator"])
  end
  subgraph bookstore["Namespace bookstore"]
    gateway["Gateway"]
    api["reviews-api"]
    orders["orders"]
  end
  subgraph rdata["Namespace reviews-data"]
    db[("reviews-db")]
  end
  reader -->|"Post or read a review"| gateway
  moderator -->|"Hide or restore a review"| gateway
  gateway -->|"Route /api/reviews"| api
  api -->|"Did this reader buy the book?"| orders
  api -->|"Insert and select reviews"| db
```

## STRIDE: per element and per interaction

STRIDE names six threat types, one per letter. The OWASP cheat sheet pairs each
with the security property it attacks ([OWASP cheat sheet][owasp-cs]).

| Letter | Threat | Property |
|---|---|---|
| S | Spoofing | Authentication |
| T | Tampering | Integrity |
| R | Repudiation | Accounting |
| I | Information disclosure | Confidentiality |
| D | Denial of service | Availability |
| E | Elevation of privilege | Authorization |

There are two ways to apply the letters to a DFD. Each asks a different
question and produces a different list.

**Per element.** The method asks each element the letters that fit its type.
Larry Osterman's post in the Microsoft series gives the chart
([Osterman][ms-stride]).

| Element type | Letters |
|---|---|
| External entity | S R |
| Process | S T R I D E |
| Data store | T I D, and R when the store holds logs |
| Data flow | T I D |

Elevation of privilege never applies to a data store, because a store holds
data and runs at no privilege level. Counted on the reviews diagram, the chart
gives 4 questions for the two external entities, 18 for the three processes, 3
for the data store and 15 for the five flows: 40 in all. Lab part 2 prints
the count. The same author warns that a component with a relatively tiny diagram
has at least 18 different threats under the method, and that many or most of
them are not meaningful ([STRIDE per element][ms-per-element]). The 40 is the
size of the first pass, not a measure of risk. Each question still needs an
answer or a reason to skip it.

**Per interaction.** An interaction is a tuple of origin, destination and the
flow between them, such as a customer sending credentials to a cloud system.
The method visits each interaction in the DFD once and applies a mapping table
that says which letters fit it. The documentation describes that table as too
complex to use without a reference chart ([Mbaka and Tuma][arxiv]). The
reviews diagram has five interactions, and lab part 2 lists them. The lab computes
no per-interaction question count, so this chapter gives none.

**Which to use.** Use per element for a first pass by someone new: the chart is
short, and it gives one list per element. Use per interaction for a flow that
crosses a trust boundary, because the tuple names both ends of the crossing and
the flow between them. The procedure below does the first and then the second.

## A CIA tag on each asset

[FIPS 199][fips199] sorts information by the potential impact of a loss of
confidentiality, integrity or availability, on three levels: low, moderate and
high. The lab writes each asset's tag in the same form, one letter for each
property and a level after it, such as `C:H I:H A:M`. The table gives the tags
the lab's Bookstore model carries for A1 to A8. They are the author's ratings,
not output from the standard, which gives the levels and the method and rates
no asset.

| Asset | C | I | A |
|---|---|---|---|
| A1 Order and customer records | H | H | M |
| A2 Database and broker credentials | H | H | M |
| A3 Payment provider credentials | H | H | L |
| A4 Cluster credentials | H | H | M |
| A5 Declared state in Git | L | H | M |
| A6 Container images and digests | L | H | M |
| A7 Storefront availability | L | L | H |
| A8 Audit records | M | H | M |

[THREAT-MODEL.md][tm-md] carries no tags. They live in the lab's model, and
Lab part 5 shows the check that every asset there has one.

The tag picks which letters to spend time on. A5 and A6 are C:L and I:H, so the
time goes to tampering and not to disclosure. A7 is C:L and I:L with A:H, so it
goes to denial of service. The tag guides the review. It does not replace the
per-element or per-interaction list. pytm has no field for it, so the lab
writes the tag in the description of each `Data` object.

## Attack trees: AND and OR

An attack tree puts the attacker's goal at the root and the ways of reaching it
below. Bruce Schneier described the method in Dr. Dobb's in December 1999
([Schneier][schneier]). An OR node lists alternatives: any one child is enough.
An AND node lists steps toward the same goal: all its children have to happen.
A node can also carry a value such as a cost or a probability.

This tree carries no values. Every node is true or false for an attacker, so
the lab can count paths without inventing a cost for any step. The goal is the
payment provider credentials (A3), the Secret the payments-worker Pod uses to
reach its provider. There are four routes in, and a fifth that needs no step
beyond reading Git.

```mermaid
flowchart TD
  G(["Goal: read the payment provider credentials (A3)"])
  G --> API["AND: through the API server"]
  G --> POD["AND: inside the payments-worker Pod"]
  G --> ETCD["AND: from etcd"]
  G --> NODE["AND: from the node"]
  G --> L12["L12 read the value from a manifest in Git"]
  API --> OAPI["OR: hold a credential that reaches the API"]
  OAPI --> L1["L1 steal an operator kubeconfig"]
  OAPI --> L2["L2 read a mounted ServiceAccount token"]
  API --> L3["L3 an RBAC rule lets the holder get that Secret"]
  POD --> OPOD["OR: run code in the Pod"]
  OPOD --> L4["L4 a compromised dependency in the image"]
  OPOD --> L5["L5 kubectl exec with a credential that may exec"]
  POD --> L6["L6 the Secret is mounted in the Pod"]
  ETCD --> OETCD["OR: reach etcd"]
  OETCD --> L7["L7 root on a control-plane node"]
  OETCD --> L8["L8 etcd client port takes a client with no certificate"]
  ETCD --> L9["L9 Secrets are stored unencrypted at rest"]
  NODE --> L10["L10 escape the container to the node"]
  NODE --> L11["L11 read the Pod's mounted Secret files on the node"]
```

The twelve leaves are this author's reading of rows I1, I2, I4, I6, I7, S2, E4
and E5 of the [Bookstore threat model][tm-md]. That file states each threat and
the control it relies on, so the tree does not restate them.

A path is a set of leaves that, all true, reach the goal. With no control the
tree holds eight paths. The lab orders the controls greedily: at each step it
picks the one that closes the most paths still open. Lab part 3 prints the order.
A narrow Role per workload closes two paths (L1 AND L3, L2 AND L3).
Encryption at rest closes two (L7 AND L9, L8 AND L9). No `pods/exec` in any
Role closes L5 AND L6, restricted Pod Security with a patched runtime closes
L10 AND L11, and no Secret values in Git closes L12. Five controls leave one
path open. The order is a teaching order, not a ranking of which control
matters most.

One caveat on the second control. L7 AND L9 closes only when the key is held
outside the node (KMS v2, [05.04][ch0504]). With the lab's secretbox key on the
node, root on the control plane reads the key as well as the data, so
encryption at rest closes L8 AND L9 (an unauthenticated etcd client) and the
L7 AND L9 path stays open. The tree labels the control as the lab ran it, so
for the configuration the guide teaches the "closes 2, 4 left" step is one
path too generous, and a second path is open at the end, not one.

Three controls close nothing more once those five are in: short-lived
credentials, `automountServiceAccountToken: false` and client certificates
required. Keep them. The tree counts paths and not depth, and "closes nothing
more" is not "drop it". The narrow Role already closes L2 AND L3, but if a
later change widens that Role the path opens again, and the token field is
what still stops L2. The baseline in [01.01][baseline] sets that field on every
workload for the same reason.

The path the tree reports as left is L4 AND L6. A compromised dependency runs in the
payments-worker Pod, and the Pod has the Secret mounted because the payments
code needs it. Every cluster control in the tree is in place, and the attacker
is the legitimate consumer, compromised. Another cluster control will not
close that path. It is a supply-chain question, which [05.03][ch0503] covers,
and an egress question, which [02.06][ch0206] covers.

## Rating a threat: likelihood and impact

The OWASP cheat sheet says a ranking "should be based on the mathematical
product of an identified threat's likelihood and its impact". It adds a
caveat: the factors can be hard to calculate, and the ranking ignores the cost
of the fix ([OWASP cheat sheet][owasp-cs]). The [OWASP Risk Rating
Methodology][owasp-rrm] writes the product as "Risk = Likelihood * Impact".
Each factor is LOW (0 to <3), MEDIUM (3 to <6) or HIGH (6 to 9), and a matrix
gives the overall severity.

The lab uses the same kind of product on a smaller scale: a likelihood from 1
to 3 times a severity from 1 to 5, so the highest score is 15. It ranks the
findings in pytm's threat library. Of 171 findings on the reviews model, 147
have a likelihood and were rated, and 24 have none and are listed as unrated,
not guessed. Seventeen rated findings score 15 and 37 score 12. The Gateway,
orders and reviews-api each have 16 findings at 12 or more.

Those numbers are not a measurement of this service. The values are the
defaults in pytm 1.4.1's threat library, which holds 114 threats, 98 of them
citing capec.mitre.org ([threat library][pytm-threats]). Its targets are
Agent, Dataflow, Datastore, ExternalEntity, LLM, Lambda, Process and Server,
so it has no rule for a Pod, a namespace or a RoleBinding. The top of the
ranking is web-application findings such as path traversal, which fits. A 15
on the Gateway is the library's default for that threat on that element type.
It says nothing about whether this Gateway was tested or is exposed. Use the
score to sort the review queue, and write the reason for each rating beside it.

## CVSS v4.0: base, environmental, and what a score is not

CVSS v4.0 scores a named flaw, one you can point to with an identifier or a
description. The [specification][cvss-spec] defines four combinations: CVSS-B
(base), CVSS-BT (base and threat), CVSS-BE (base and environmental) and
CVSS-BTE (base, threat and environmental). This guide uses CVSS-B and CVSS-BE.
The environmental group holds the security requirements CR, IR and AR and the
modified base metrics MAV, MAC, MAT, MPR, MUI, MVC, MVI, MVA, MSC, MSI and MSA.
The bands are None 0.0, Low 0.1-3.9, Medium 4.0-6.9, High 7.0-8.9 and Critical
9.0-10.0.

The specification says a score indicates "the severity of a vulnerability
relative to other vulnerabilities", and that a consumer uses it as an input to
a vulnerability management process that also weighs factors outside CVSS. A
score is therefore not a risk. A Critical on a flaw that nothing sensitive can
reach may matter less this week than a High on one that can.

The lab uses the `cvss` library at 3.6 ([PyPI][cvss-pypi]). Before it scored
anything, the lab checked the library against [FIRST's published
examples][cvss-examples]: CVE-2023-3089 scores 8.3 on its base vector and 8.1
with environmental metrics, and CVE-2022-41741 scores 7.3. The library
reproduced all three. It then scored one made-up flaw, which has no CVE and
no published score. Its base score is 9.3 (Critical). In the lab's first
environment, reachable only by reviews-api, personal data, reviews not a
critical function, it scores 8.6 (High). In a lab database that holds no data
and that no one waits on, it scores 7.3 (High). Lab part 4 shows the output.

Two lessons follow. The base score never changes with the environment, and the
environmental score does. Neither is a risk, because likelihood and the asset
are not in the vector. So CVSS rates a named flaw, and the tree and the matrix
rate a threat. The second lesson is a trap in the library: `CVSS4(vector)
.base_score` returns the score of the whole vector, environmental metrics
included. A vector with `/MAV:A/CR:H` came out lower than its base-only form.
So CVSS-B and CVSS-BE come from two vectors. This guide quotes no NVD scores.

## Why this guide does not use DREAD

DREAD rates a threat on five factors, Damage, Reproducibility, Exploitability,
Affected users and Discoverability, and combines the scores. Two critiques are
worth reading.

Adam Shostack wrote that "the most problematic aspect of DREAD is that there's
little consistency, especially in the middle", and that without calibration
different raters will not be consistent. He adds that raters tend to
underestimate things like the discoverability of bugs in their own product, and
that newer approaches such as a bug bar deal with these problems
([The DREAD Pirates][dread]).

David LeBlanc, who documented STRIDE and DREAD in *Writing Secure Code*, wrote
that neither was developed with real academic rigour. He thought DREAD a
reasonable model whose biggest problem was how the overall score was computed,
and that some groups used modified weightings ([DREADful][leblanc]).

The guide's rule follows. A threat gets a likelihood and an impact on three
levels, and their product is the rating. A named flaw gets a CVSS v4.0 score.
The reason goes beside each number, so a reader checks the rating and does not
trust a total. A DREAD sum folds those reasons into one figure.

## PASTA in a paragraph

PASTA, the Process for Attack Simulation and Threat Analysis, was presented in
2015 as an alternative to Microsoft's threat modelling method. It has seven
stages, run in order: 1 Define the Objectives, 2 Define the Technical Scope, 3
Decompose the Application, 4 Analyze the Threats, 5 Vulnerability Analysis, 6
Attack Analysis and 7 Risk and Impact Analysis. Stage 6 links threats to
vulnerabilities with an attack tree, which is the tree above ([PASTA, revision
4.4, January 2026][pasta]). This guide does not run PASTA or follow the seven
stages. It uses the tree and the rating from this chapter.

## A new service from a blank page

A new service starts with an empty page. Eight steps fill it. Each does one
action and writes down one thing, and a later step uses what an earlier one
wrote.

1. **Scope, and the one asset that matters.** Say in one sentence what the
   service does. Name the asset you would least want lost, changed or read.
   Write down: the sentence and the asset.
2. **External entities.** List every actor outside the service that sends data
   in or takes data out: people, other systems, and the operators who change
   it. Write down: the list, each entry with its type.
3. **Processes, stores and flows.** Mark the processes that do work and the
   stores that hold data. Draw one flow per interaction, a single request or
   write and not "the API". Write down: each flow as origin, destination and
   what passes between them.
4. **Trust boundaries.** Draw each line where control or trust changes: the
   Internet, a namespace, the network around a database. Name each crossing.
   Write down: each crossing and the boundary it crosses.
5. **Tag the assets C, I, A.** Use the three FIPS 199 levels. Write down: the
   three tags beside each asset.
6. **STRIDE, per element, then per interaction on each crossing.** Write down:
   each threat that applies with its letter, and each one ruled out with the
   reason.
7. **Rate, tree the top asset, choose controls.** Rate each threat by
   likelihood and impact. Draw an attack tree for the asset that ranks
   highest. Write down: the rating, the paths in the tree, and each control
   with the evidence that it holds.
8. **What you did not do, and when to reread.** Write down the threats you left
   out and why. Keep the reread triggers from the "Threat modelling as a habit"
   section of [05.09][ch0509-habit] beside the model, as a check a machine can
   run. Write down the date or event when you will answer question 4.

A model with no date on it looks finished, and nobody is asked to reopen it.

### Worked on the reviews service

The reviews model has six elements. The external entities are Reader and
Moderator. The processes are Gateway, reviews-api and orders. The data store
is reviews-db. It draws three boundaries: the Internet, namespace bookstore
and namespace reviews-data. Steps 3 and 4 give this table.

| Flow | Boundary crossed |
|---|---|
| Post or read a review | Internet to bookstore |
| Route /api/reviews | None, both in bookstore |
| Insert and select reviews | Bookstore to reviews-data |
| Did this reader buy the book? | None, both in bookstore |
| Hide or restore a review | Internet to bookstore |

Two flows cross no line, and they still get a row, because a flow that crosses
no boundary can carry a threat. The lab's per-interaction list visits all five.

The model has no flow from reviews-api to the API server. The reason is the
baseline: reviews-api mounts no ServiceAccount token, because the baseline sets
`automountServiceAccountToken: false` ([01.01][baseline]). An absent flow is a
claim, not a fact. The model says the API server is not called, and the
manifest must say the same, so check the field before you write it down. When
a later change adds a token, look first for the flow it makes real.

For reviews the asset that matters is the set of review rows in reviews-db. A
hidden review must stay hidden, and a reader must not write into the table
directly. That is this chapter's choice of scope, not a lab result.

## The live walkthrough: five minutes aloud

A review can be given aloud in about five minutes to a listener who has not
seen the diagram, so the speaker names what is on it before judging anything.

1. Name the elements by type: external entities, processes and stores.
2. Walk each flow that crosses a boundary.
3. For each, say the threat as one STRIDE letter, the control, the evidence
   that the control holds, and the residual risk.
4. Stop at the most valuable asset and draw its attack tree.
5. End by answering question 4 aloud.

The script below runs the pass over the reviews diagram. It uses the names and
counts the lab's model reports and no new numbers. The controls and evidence
are hypothetical, because the reviews service does not exist in the lab. They
show the form. For the STRIDE rows of the real Bookstore services, read
[00.08][ch0008] beside it.

```text
The diagram has two external entities, Reader and Moderator, outside the
cluster on the Internet. Three processes: Gateway, reviews-api and orders.
One data store: reviews-db. Three boundaries: the Internet, namespace
bookstore and namespace reviews-data.

The Reader flow, post or read a review, crosses from the Internet into
bookstore. Threat: I. A hidden review must not reach a reader.
Control: reads go through reviews-api, which filters hidden rows.
Evidence: a test that asks for a hidden review and gets nothing back.
Residual risk: a filter bug the test does not cover.

The Moderator flow, hide or restore a review, crosses the same line.
Threat: S. A reader could send a hide request that claims to be a moderator.
Control: the Gateway accepts hide requests only with a moderator identity.
Evidence: a test that sends a reader's identity and sees it refused.
Residual risk: a stolen moderator credential.

The write flow, reviews-api to reviews-db, crosses from bookstore into
reviews-data. Threat: T. Another workload could write rows directly.
Control: reviews-db accepts writes from reviews-api only.
Evidence: the policy that says so, and a refused write from another Pod.
Residual risk: a compromised reviews-api can still write any row.

The purchase check, reviews-api to orders, crosses no line. Say so out
loud. It is a check to make, not a finding.

The asset that matters is the review rows in reviews-db. Draw its tree.
The root is a hidden review reaching a reader, or a row changed by someone
who is not a moderator. The leaves are the paths we just walked, joined with
AND where two steps are needed and OR where either will do.

Question four, aloud: we ran the procedure on these flows. The model does
not yet cover the Moderator's own client. We reread when a trigger fires,
and the date in the file is when we ask again.
```

Every flow that crosses a line gets a letter, a control, a piece of evidence
and a residual risk, and the last thing said is the answer to question 4.

## One default tool, and when to pick another

The default tool is [pytm][pytm], which models a system as a Python file. The
lab ran version 1.4.1, published on 2026-11-01 ([release][pytm-release]). It
needs Python 3.11 or later. The elements, flows and boundaries are objects in
the file. `--json` writes them to a file, and `--dfd` writes Graphviz source to
standard output, which `dot` turns into a picture.

pytm was chosen for three reasons, and none is a claim that it is the best
tool. The release publishes a SHA-256 for its wheel, so the install can be
checked against a digest the project itself published. The model is a Python
file, so a reviewer reads its diff like any code change. And it runs offline,
with one dependency, pydantic.

Two other tools are worth knowing, each for one case.

- [Threagile][threagile] reads a model written in YAML and checks risk rules
  against it. Pick it when you want the model in a data format with rules run
  over it. Its last versioned release is v0.9.1 of 2024-07-30 (a rolling "stable"
  release of 2024-11-20 also carries no assets), and its releases carry no
  binary assets. Cited, not run.
- [OWASP Threat Dragon][threat-dragon] is a drawing application. Pick it when
  the diagram is what the team works on and the threats sit beside the shapes
  they belong to. Its latest release is v2.6.2 of 2026-05-10. Cited, not run.

pytm's threat library has the limit described above: its targets are
web-application element types, so it raises nothing about a missing
NetworkPolicy or a mounted token. That shapes the split between the two
files. The rows of THREAT-MODEL.md stay hand-written, with the Kubernetes
threats, their controls and their evidence. The model in code carries only what
a machine can check: the assets with their tags and the trust boundaries with
their crossings.

## Hands-on: a threat model as code

This lab keeps a threat model in a Python file, so the model can be run,
counted and diffed. It also shows the limit: a model holds only what its author
wrote into it. The step numbers below are the transcript's, and the chapter
groups them into six lab parts.

### Lab header

- **Tier:** A. The lab used no cluster and never called `kubectl`. The workflow
  input was `cluster=none` on every run, so the transcript header still reads
  "a kind cluster of 0 nodes". The lab created no cluster.
- **Runner:** a GitHub Actions runner, Ubuntu 26.04.1 LTS, 4 vCPU, about 16 GiB
  of memory, as the transcript header records.
- **Versions:** Python 3.14.4, pytm 1.4.1, cvss 3.6, pydantic 2.14.4 and
  pydantic-core 2.50.5.
- **Run:** [run 48636508822][run] (attempt 1), job time 25 s. Run 1 (job time 24 s) passed
  too and differs only by the step 5 check, added afterwards.
- **Script:** `full-guide/examples/security-lab/labs/18-01.sh`.
- **Pip hashes:** the pinned pydantic-core hashes cover Linux x86-64 and macOS
  arm64 only.
- **Transcript:** `full-guide/examples/security-lab/evidence/18-01.txt`. Every
  output block below is copied from it.
- **Downloads:** the pytm wheel, checked against the SHA-256 its release lists,
  and six more wheels from PyPI in hash-checking mode. Nothing reaches a cloud
  service.
- **Cleanup:** one temporary directory, removed on exit. No namespace is
  created and nothing named `p18-01-*` exists afterwards.
- **Where the models live:** only inside the lab script. The pytm models and
  the check scripts are not committed under `examples/bookstore` or added to
  the guide's CI.

**Run it with its script.** Steps 3 onward below are the script's output, not
commands to type in an empty directory. The script writes `requirements.txt`,
the report scripts, `reviews.py`, `threat-model/` and `stale_demo.py` itself,
and it makes and activates its own virtual environment, so it does not touch
the system Python (a bare `pip install` into a distribution-managed Python
fails under PEP 668). It needs Python 3.11 to 3.14 and network access.
Locally:

```bash
bash full-guide/examples/security-lab/labs/18-01.sh
```

On a GitHub Actions runner, which is how the cited run was made:

```bash
gh workflow run lab-on-runner.yml -f script=18-01 \
  -f chapter=18-devsecops-practice/01-threat-modelling-as-a-method.md \
  -f cluster=none
gh run download RUN_ID --name lab-18-01
```

This block is from the lab's workflow inputs and was not run as part of
writing this chapter.

**What did not work the first time.**

- Threagile was the first choice and was dropped. Its releases carry no binary
  assets, so there is no published digest to check a download against, and the
  Docker engine was unreachable when the image was tried.
- `pytm --json` writes `"protocol": ""` and `"dstPort": -1` for a flow whose
  model sets both. Step 5 shows it, so the checks read names only.
- `CVSS4(vector).base_score` in cvss 3.6 includes the environmental metrics.
  Step 11 computes each score from its own vector.
- The GitHub docs page fetched the same day said `ubuntu-latest` maps to 24.04.
  The runner was 26.04.1, so the versions come from the transcript header.

### Lab part 1: install the tools at pinned versions

Step 1 checks the Python version, downloads the pytm wheel and compares its
digest with the one the release lists.

```bash
python3 --version
```

<!-- gate: output -->

```text
Python 3.14.4
```

```bash
curl -sSfL -O https://github.com/OWASP/pytm/releases/download/v1.4.1/pytm-1.4.1-py3-none-any.whl
```

```bash
echo "6c9b17faa2959ec96071def048512d4d025bd4a7d1c02971d660b80455fa4708  pytm-1.4.1-py3-none-any.whl" | shasum -a 256 -c
```

<!-- gate: output -->

```text
pytm-1.4.1-py3-none-any.whl: OK
```

A check that only ever prints `OK` proves little. Step 2 is a deliberate
failure: the same check with a digest of zeros, to show what it does when the
file does not match.

```bash
echo "0000000000000000000000000000000000000000000000000000000000000000  pytm-1.4.1-py3-none-any.whl" | shasum -a 256 -c; echo "exit=$?"
```

<!-- gate: output -->

```text
pytm-1.4.1-py3-none-any.whl: FAILED
shasum: WARNING: 1 computed checksum did NOT match
exit=1
```

The exit status is 1, so a pipeline running this check stops. Step 3 installs
from `requirements.txt`, which the lab script writes. It names the verified
pytm wheel by path with its digest and six PyPI packages by version with their
hashes. pydantic-core lists eight hashes, for the CPython 3.11 to 3.14 wheels
on Linux x86-64 and macOS arm64.

```bash
python -m pip install --disable-pip-version-check -q --require-hashes --only-binary=:all: -r requirements.txt && echo "installed with --require-hashes"
```

<!-- gate: output -->

```text
installed with --require-hashes
```

```bash
python -m pip list --disable-pip-version-check --format=freeze | grep -i -E '^(pytm|cvss|pydantic|pydantic[-_]core)=='
```

<!-- gate: output -->

```text
cvss==3.6
pydantic==2.14.4
pydantic_core==2.50.5
pytm==1.4.1
```

Hash-checking mode makes pip require a hash for every requirement, and every
requirement must be pinned to a version, a path or a URL
([pip documentation][pip-secure]). With `--only-binary=:all:` it also refuses
source distributions, which would run build scripts on your machine. A mismatch
stops the install with an error.

### Lab part 2: the reviews model from a blank page

The model below is the lab's `reviews_base.py`. It declares the boundaries, the
five element types, the data and the flows. The lab appends `tm.process()` to
run it. Step 9 inserts a block of controls before that line.

```python
from pytm import (TM, Actor, Boundary, Classification, Data, Dataflow,
                  Datastore, DatastoreType, Server)

tm = TM("reviews")
tm.description = "Book reviews for the Bookstore"
tm.isOrdered = True

internet = Boundary("Internet")
ns_bookstore = Boundary("Namespace bookstore")
ns_data = Boundary("Namespace reviews-data")

reader = Actor("Reader")
reader.inBoundary = internet
moderator = Actor("Moderator")
moderator.inBoundary = internet

gateway = Server("Gateway")
gateway.inBoundary = ns_bookstore
api = Server("reviews-api")
api.inBoundary = ns_bookstore
orders = Server("orders")
orders.inBoundary = ns_bookstore
db = Datastore("reviews-db")
db.inBoundary = ns_data
db.type = DatastoreType.SQL

review = Data("Review text", classification=Classification.PUBLIC,
              isStored=True)
who = Data("Reviewer identity", classification=Classification.SENSITIVE,
           isPII=True, isStored=True)

f1 = Dataflow(reader, gateway, "Post or read a review")
f1.protocol, f1.dstPort, f1.data = "HTTPS", 443, review
f2 = Dataflow(gateway, api, "Route /api/reviews")
f2.protocol, f2.dstPort, f2.data = "HTTP", 8080, review
f3 = Dataflow(api, db, "Insert and select reviews")
f3.protocol, f3.dstPort, f3.data = "PostgreSQL", 5432, [review, who]
f4 = Dataflow(api, orders, "Did this reader buy the book?")
f4.protocol, f4.dstPort, f4.data = "HTTP", 8080, who
f5 = Dataflow(moderator, gateway, "Hide or restore a review")
f5.protocol, f5.dstPort, f5.data = "HTTPS", 443, review
```

Step 4 runs the model and prints what it declares. The small report scripts
(`dfd_report.py`, `stride_report.py`, `rank_findings.py`, `count_findings.py`)
are in the lab script. They read the JSON dump.

```bash
python reviews.py --json reviews.json
```

```bash
python dfd_report.py reviews.json
```

<!-- gate: output -->

```text
external entity  2  Reader; Moderator
process          3  Gateway; reviews-api; orders
data store       1  reviews-db
data flow        5  Post or read a review; Route /api/reviews; Insert and select reviews; Did this reader buy the book?; Hide or restore a review
trust boundary   3  Internet; Namespace bookstore; Namespace reviews-data
data classified: 2
```

Check these counts against what you meant to build. A missing flow or boundary
here is a gap in the model, and nothing later will find it.

Step 5 reads back one value before a diff is built on the dump. The model sets
HTTPS and port 443 on the first flow.

```bash
python -c "import json; f = json.load(open('reviews.json'))['flows'][0]; print({k: f[k] for k in ('name', 'protocol', 'dstPort')})"
```

<!-- gate: output -->

```text
{'name': 'Post or read a review', 'protocol': '', 'dstPort': -1}
```

The dump keeps neither value. A diff of protocols or ports would show no
change even when one changed, so read back one value you set before you trust
a dump.

Step 6 emits the same model as Graphviz source. Two counts check the drawing:
the boundary clusters and the arrows. The lab did not render an image, so this
chapter shows none.

```bash
python reviews.py --dfd | grep -c 'subgraph cluster_boundary'
```

<!-- gate: output -->

```text
3
```

```bash
python reviews.py --dfd | grep -c -e '->'
```

<!-- gate: output -->

```text
5
```

Three clusters match three boundaries, and five arrows match five flows. Step
7 counts the STRIDE questions and lists the five interactions.

```bash
python stride_report.py reviews.json
```

<!-- gate: output -->

```text
element type     count  letters      questions
external entity      2  S R                  4
process              3  S T R I D E         18
data store           1  T I D                3
data flow            5  T I D               15
STRIDE per element asks 40 questions of this diagram
STRIDE per interaction visits 5 (origin, destination, flow) interactions:
  Reader -> Gateway: Post or read a review
  Gateway -> reviews-api: Route /api/reviews
  reviews-api -> reviews-db: Insert and select reviews
  reviews-api -> orders: Did this reader buy the book?
  Moderator -> Gateway: Hide or restore a review
```

Use the 40 to size the review and not to measure coverage. A data store is not
asked about elevation of privilege, so reviews-db takes 3 questions.

Step 8 ranks the findings. Each rated finding scores its likelihood (1 to 3)
times its severity (1 to 5). A finding with no likelihood is listed as unrated
and is not guessed.

```bash
python rank_findings.py reviews.json
```

<!-- gate: output -->

```text
findings: 171, rated: 147, unrated: 24
rated findings by score (likelihood 1..3 x severity 1..5): 15: 17, 12: 37, 9: 9, 8: 17, 6: 46, 5: 3, 4: 5, 3: 9, 2: 4
top 8:
  15  Did this reader buy the book? DS06   Data Leak
  15  Gateway                    AC06   Using Malicious Files
  15  Gateway                    AC17   Session Hijacking - ServerSide
  15  Gateway                    HA01   Path Traversal
  15  Gateway                    SC02   XSS Targeting Non-Script Elements
  15  Hide or restore a review   DS06   Data Leak
  15  Insert and select reviews  DS06   Data Leak
  15  Post or read a review      DS06   Data Leak
findings scoring 12 or more, by element:
  16  Gateway
  16  orders
  16  reviews-api
   1  Did this reader buy the book?
   1  Hide or restore a review
   1  Insert and select reviews
   1  Post or read a review
   1  Route /api/reviews
   1  reviews-db
```

The by-score counts sum to 147, the rated findings. The top eight are one
data-leak finding, DS06, on four flows, and four web-application findings on
the Gateway. The 24 unrated findings need a reader's judgement. The number
ranks findings against each other and does not measure risk in production.

Step 9 asserts seven controls on `reviews-api` and runs the model again.

```bash
cat reviews_controls.py
```

<!-- gate: output -->

```text
api.controls.validatesInput = True
api.controls.sanitizesInput = True
api.controls.encodesOutput = True
api.controls.authenticatesSource = True
api.controls.authorizesSource = True
api.controls.hasAccessControl = True
api.controls.handlesResourceConsumption = True
```

```bash
python reviews_controlled.py --json reviews_controlled.json
```

```bash
python count_findings.py reviews.json reviews_controlled.json
```

<!-- gate: output -->

```text
reviews.json               findings: 171, on reviews-api:  44
reviews_controlled.json    findings: 146, on reviews-api:  19
```

Seven lines took 25 findings off the model, from 171 to 146, and all 25 were on
`reviews-api`, which went from 44 to 19. No handler exists in this lab, so no
code changed. An assertion such as `validatesInput = True` is a claim, and the
model takes it as given. Three things can catch a wrong claim. A code review
reads the handler. The gates in [05.07][ch0507] enforce what a manifest or the
cluster can show, which is not what a handler does. The review checklist in
[05.09][ch0509] asks a reviewer to confirm each claim. Treat every `= True` in
a model as a line to review and not as a result.

### Lab part 3: an attack tree for the payment credentials

Step 10 builds the tree from the section above, lists the paths that reach the
goal, and orders the controls that close them. No workload is applied in this
chapter.

```bash
python attack_tree.py
```

<!-- gate: output -->

```text
OR  read the payment provider credentials (A3)
  AND through the API server
    OR  hold a credential that reaches the API
          L1 steal an operator kubeconfig   [closed by: short-lived credentials]
          L2 read a mounted ServiceAccount token from a compromised Pod   [closed by: automountServiceAccountToken: false]
        L3 an RBAC rule lets the holder get that Secret   [closed by: one narrow Role per workload]
  AND inside the payments-worker Pod
    OR  run code in the Pod
          L4 a compromised dependency in the image
          L5 kubectl exec with a credential that may exec   [closed by: no pods/exec in any Role]
        L6 the Secret is mounted in the Pod
  AND from etcd
    OR  reach etcd
          L7 root on a control-plane node
          L8 the etcd client port takes a client with no certificate   [closed by: client certificates required]
        L9 Secrets are stored unencrypted at rest   [closed by: encryption at rest]
  AND from the node
        L10 escape the container to the node   [closed by: restricted Pod Security and a patched runtime]
        L11 read the Pod's mounted Secret files on the node
      L12 read the value from a manifest in Git   [closed by: no Secret values in Git]

paths to the root with no control: 8
  L1 AND L3
  L10 AND L11
  L12
  L2 AND L3
  L4 AND L6
  L5 AND L6
  L7 AND L9
  L8 AND L9

close the control that removes the most remaining paths, one at a time:
  1. one narrow Role per workload: closes 2, 6 left
  2. encryption at rest: closes 2, 4 left
  3. no pods/exec in any Role: closes 1, 3 left
  4. restricted Pod Security and a patched runtime: closes 1, 2 left
  5. no Secret values in Git: closes 1, 1 left

controls that close nothing more once those are in place (kept for depth): short-lived credentials; automountServiceAccountToken: false; client certificates required

what is left once every control above is in place:
  L4 AND L6
```

Read `L1 AND L3` as both steps happening: an operator kubeconfig is stolen (L1)
and an RBAC rule lets its holder get the Secret (L3). The path left is `L4 AND
L6`, and neither leaf has a control in the tree. So this part ends with a
residual path to watch, and not a tree with every branch closed. The tree
shows only the paths someone thought of, and its leaf labels are judgements.

### Lab part 4: CVSS v4.0, base and environmental

Step 11 cross-checks the library against FIRST's examples, then scores the
made-up flaw. The flaw's base vector is
`CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N`. The lab
appends `/MAV:A/CR:H/IR:H/AR:L` for reviews-db and `/MAV:A/CR:L/IR:L/AR:L` for
the lab database.

```bash
python score_cvss.py
```

<!-- gate: output -->

```text
cross-check against FIRST's published examples:
  CVE-2023-3089 base                 library 8.3  FIRST 8.3  match
  CVE-2023-3089 base+environmental   library 8.1  FIRST 8.1  match
  CVE-2022-41741 base                library 7.3  FIRST 7.3  match

one flaw, three scores:
   9.3 Critical CVSS-B  base only
   8.6 High     CVSS-BE reviews-db: reachable only by reviews-api, PII, reviews not critical
   7.3 High     CVSS-BE a lab database: no data, no one waits on it
```

The three matches show the library reproduces FIRST's numbers, one with
environmental metrics, so the made-up flaw's output is worth reading. The 8.6
and 7.3 are the library's output for an invented flaw and not published
scores. The base rating is Critical, and both environments rate it High.

### Lab part 5: the Bookstore model, diffed against THREAT-MODEL.md

[THREAT-MODEL.md][tm-md] lists assets A1 to A8, actors R1 to R6, trust
boundaries TB1 to TB10 and entry points EP1 to EP9. A reviewer reads it. A
script needs something smaller and stricter, so the lab also keeps a coarse
model of the same system as code, in `threat-model/bookstore.py`. It has
assets A1 to A8, each with its tag in the description, four external entities
(R1, R2, R3 and R6), eight infrastructure elements, and eleven flows: one for
each of TB1 to TB10 and a second `TB7 operator`.

`threat-model/check_model.py` reads the model's JSON next to the document. It
compares asset IDs and names, requires a CIA tag on each asset, and compares
trust boundary IDs. It does not decide whether the threats are right. It
decides whether the document and the model still describe the same system.
The lab script builds a throwaway repository laid out like the Bookstore
directory, and the commands run from its root.

Step 12 runs the model and the check against the document as it stands.

```bash
python threat-model/bookstore.py --json ../bookstore.json
python threat-model/check_model.py THREAT-MODEL.md ../bookstore.json; echo "exit=$?"
```

<!-- gate: output -->

```text
assets: 8 in THREAT-MODEL.md, 8 in the model, 8 with a CIA tag
trust boundaries: 10 in THREAT-MODEL.md, 10 in the model
model and document agree
exit=0
```

Both sides agree on eight assets and ten boundaries, and each asset in the
model carries a tag, so the check exits 0.

Step 13 is a deliberate failure. The `awk` command copies the document one
directory up and adds asset A9 after A8 and boundary TB11 after TB10, as a pull
request that forgot the model would. The real file is untouched, and the model
is not rebuilt.

```bash
awk '{print} /^\| A8 \|/ {print "| A9 | Review text and reviewer identity | Postgres in reviews-data |"} /^\| TB10 \|/ {print "| TB11 | Gateway to the reviews-api Pod | R1 |"}' THREAT-MODEL.md > ../THREAT-MODEL.drifted.md
python threat-model/check_model.py ../THREAT-MODEL.drifted.md ../bookstore.json; echo "exit=$?"
```

<!-- gate: output -->

```text
assets: 9 in THREAT-MODEL.md, 8 in the model, 8 with a CIA tag
trust boundaries: 11 in THREAT-MODEL.md, 10 in the model
DRIFT: A9 is in THREAT-MODEL.md and not in the model
DRIFT: TB11 is only in THREAT-MODEL.md
2 difference(s)
exit=1
```

The check names each difference and exits 1, before a reviewer reads the pull
request. Its scope is narrow. It does not cover threat rows, so a threat added
or retired in the document is not compared. It does not cover R4 and R5, which
are attackers and not elements of the system, or the entry points, or the
protocols on each flow. It covers what the DFD and the document both name.

The check reads the live THREAT-MODEL.md. A later chapter that adds an asset or
a trust boundary will fail step 12 unless the same pull request updates the
lab's Bookstore model. That is the intent, and it is also why this lab can fail
later.

### Lab part 6: the stale-model check

[Chapter 05.09][ch0509-habit] lists six things that make a threat model out of
date. Four of them show up as file paths in a diff, so the check reads the
diff. An incident or a finding the model did not name leaves no file, and a
registry entry that names the service sits at the repository root, so a person
raises those two. The four file triggers are regexes matched against the paths
in the diff.

- An entry point: `40-services`, `50-ingress`, `51-gateway`.
- An identity: `05-serviceaccounts-rbac`.
- A secret or a data store: `12-redis`, `13-rabbitmq`, `16-db-credentials`,
  `20-postgres`.
- A base image or a dependency: `app/*/Dockerfile`, `go.mod`.

These patterns watch the raw manifests and the app directories only. Extend
the regexes for the Helm chart, any Kustomize overlay, `operators/` and any
other path that declares the same Service, ServiceAccount or Secret, and for
a storefront package change, which none of them matches.

The rule: a fired trigger with no change to `THREAT-MODEL.md` or to
`threat-model/` in the same diff fails. A diff that fires no trigger passes.
This is the lab's `threat-model/stale_check.sh`.

```bash
#!/usr/bin/env bash
# Fail when a diff touches a file that a reread trigger of 05.09 names and the
# same diff leaves THREAT-MODEL.md and threat-model/ alone. Usage: BASE HEAD.
changed=$(git diff --name-only "$1" "$2")
fired=0
trigger() {
  local hits; hits=$(printf '%s\n' "$changed" | grep -E "$2")
  if [ -n "$hits" ]; then fired=1; echo "trigger fired: $1"; printf '%s\n' "$hits" | sed 's/^/  /'; fi
}
trigger 'an entry point' '^raw-manifests/(40-services|50-ingress|51-gateway)'
trigger 'an identity' '^raw-manifests/05-serviceaccounts-rbac'
trigger 'a secret or a data store' '^raw-manifests/(12-redis|13-rabbitmq|16-db-credentials|20-postgres)'
trigger 'a base image or a dependency' '^app/[^/]+/(Dockerfile|go\.mod)'
if [ "$fired" = 0 ]; then echo "no trigger fired"; exit 0; fi
if printf '%s\n' "$changed" | grep -Eq '^(THREAT-MODEL\.md|threat-model/)'; then
  echo "the model changed in the same diff"; exit 0
fi
echo "STALE: a trigger fired and the model did not change"; exit 1
```

Step 14 runs it on a branch named `docs` that edits only `app/README.md`.
Nothing on the trigger list changed, so it passes.

```bash
bash threat-model/stale_check.sh base docs; echo "exit=$?"
```

<!-- gate: output -->

```text
no trigger fired
exit=0
```

Step 15 is a deliberate failure. A pull request adds the identity and the
Service for the reviews-api and leaves the model alone. The lab appends these
two documents to `raw-manifests/05-serviceaccounts-rbac.yaml` and
`raw-manifests/40-services.yaml` in its throwaway repository.

```bash
cat >>raw-manifests/05-serviceaccounts-rbac.yaml <<'YAML'
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: reviews-api-sa
  namespace: bookstore
automountServiceAccountToken: false
YAML
cat >>raw-manifests/40-services.yaml <<'YAML'
---
apiVersion: v1
kind: Service
metadata:
  name: reviews-api
  namespace: bookstore
spec:
  selector:
    app: reviews-api
  ports:
    - port: 8080
      targetPort: 8080
YAML
```

The ServiceAccount does not auto-mount a token, as the baseline requires. No
workload is applied, so no Pod needs the rest of the baseline.

```bash
bash threat-model/stale_check.sh base pr-no-model; echo "exit=$?"
```

<!-- gate: output -->

```text
trigger fired: an entry point
  raw-manifests/40-services.yaml
trigger fired: an identity
  raw-manifests/05-serviceaccounts-rbac.yaml
STALE: a trigger fired and the model did not change
exit=1
```

Two triggers fire, one for each file, and the check exits 1 because the model
did not change in the same diff. Step 16 keeps the same two manifests and also
edits the `Last reviewed` line of THREAT-MODEL.md.

```bash
bash threat-model/stale_check.sh base with-model; echo "exit=$?"
```

<!-- gate: output -->

```text
trigger fired: an entry point
  raw-manifests/40-services.yaml
trigger fired: an identity
  raw-manifests/05-serviceaccounts-rbac.yaml
the model changed in the same diff
exit=0
```

It passes, and it cannot tell a reread from a touch. It sees that the model
file is in the diff. It does not see whether anyone read the system again or
whether the review date is true. The reviewer who reads the change makes it
honest. The check only makes sure the change is there.

Step 17 tries pytm's own staleness option, `--stale_days`, on a fresh clone of
the repository. The model script names the changed manifest as a source file.

```bash
python stale_demo.py --stale_days 1; echo "exit=$?"
```

<!-- gate: output -->

```text
Checking for code 1 days older than this model.
Model script stale_demo.py is only 1 days newer than source code file raw-manifests/05-serviceaccounts-rbac.yaml

exit=0
```

```bash
python -c "import os; d = abs(os.stat('stale_demo.py').st_mtime - os.stat('raw-manifests/05-serviceaccounts-rbac.yaml').st_mtime); print('the two files were written', 'within 5 seconds of each other' if d < 5 else 'more than 5 seconds apart')"
```

<!-- gate: output -->

```text
the two files were written within 5 seconds of each other
```

The printed line is not a stale alert. It is pytm's "model is newer" message,
and the lab produced it by accident. The lab copied `stale_demo.py` into the
clone after the checkout, so the model was a few seconds newer than the
source. The "1 days" is the floor of a negative sub-day difference: the code
computes `(src_mtime - tm_mtime).days`, and a timedelta of minus three seconds
has `.days == -1`. The exit code was 0. The real alert reads "This model is N
days older than" a source file, and it needs the model to be older than the
source by the limit. On a bare clone every file gets the same modification
time, so that alert never fires and a model that is genuinely stale passes
unseen. The option measures clocks, and a checkout resets them. Use a diff and
not a clock, as steps 14 to 16 do.

**CI shape.** The script runs `git diff --name-only "$1" "$2"`, two dots,
which compares the two refs directly. On a pull request whose base branch has
moved, that lists the base's newer commits as changes, so the job passes the
merge base as the first ref and not the branch tip. The lab history is linear,
so its transcript cannot show the difference. A pull request job runs the
diff, then the trigger check, then the model check. This is a fragment, not run here, and this chapter does not
add it to the guide's CI.

```bash
# shape only: not run by this chapter
git diff --name-only base...head
bash threat-model/stale_check.sh "$(git merge-base origin/main HEAD)" HEAD
python threat-model/bookstore.py --json bookstore.json
python threat-model/check_model.py THREAT-MODEL.md bookstore.json
```

### Clean up

The temporary directory is removed on exit. The run wrote nothing outside it and
used no cluster, so there is nothing to delete.

## Cited, not run

- **Threagile.** [Threagile][threagile] models a system in YAML and checks risk
  rules against it. Its releases v0.9.0 (2024-02-03) and v0.9.1 (2024-07-30)
  carry no binary assets. The Docker Hub image, tag `0.9.1`, has the digest
  `sha256:abb9eccb111a2059c4876759a24245db02ad295b1608d3a4634ec250f38d9640`.
  Not run: there is no published binary digest to verify, and the Docker engine
  was unreachable when the image was tried.
- **OWASP Threat Dragon.** A free drawing application for threat models, latest
  release v2.6.2 of 2026-05-10 ([project][threat-dragon]). Not run: the lab
  checks a text model with scripts.
- **PASTA.** Seven stages, named above ([PASTA chapter][pasta]). Not run: it is
  a method and not a tool, and nothing here depends on it.
- **STRIDE per-interaction question counts.** The lab counts interactions only.
  The mapping table is cited ([arXiv 2208.01524][arxiv]) and not computed.
- **The diff and stale-model checks as a job in the guide's CI.** Shown as a
  fragment, not added or run there. Which job blocks a merge is a design
  question for the integration step.
- **Two of the six 05.09 triggers.** A registry entry that names the service,
  and an incident or an unnamed finding, leave no file for the check to match,
  so a person raises them. pytm's own mtime-based `--stale_days` is the only
  built-in alternative, and step 17 showed that it measures clocks, which a
  fresh clone resets ([pytm README][pytm-readme]).

## How it works under the hood

The lab used no cluster. Everything ran as Python and shell on one runner.

pytm reads a Python file and turns it into findings. The model file declares
the system, the threat library is matched against that declaration, and each
match is a finding. The findings go into a JSON dump, and the lab's scripts
read the dump and not pytm. The README lists the element types: `TM`,
`Element`, `Server`, `ExternalEntity`, `Datastore`, `Actor`, `Process`,
`Dataflow`, `Boundary`, `Lambda`, `LLM` and `Agent` ([README][pytm-readme]).

**Controls are flags, and findings are Booleans over them.** Every element has
a `controls` set. Each flag, such as `validatesInput`, is an assertion written
in the model file, and pytm does not test it. Each threat in the library has a
condition written as a string that tests flags such as
`target.controls.validatesInput is False`, joined with other tests. A finding
is a threat whose condition is true for an element it targets. Setting a flag
to `True` makes the condition false and the finding goes, which is the 171 to
146 of step 9.

**The JSON dump.** `--json` writes the model and its findings to a file that a
script can read without rerunning pytm. Read it for counts, IDs and ratings.
Do not read it for every field, as step 5 showed.

**The tree solver.** The tree reduces to path sets, where each path is a set of
leaves that reaches the goal. An OR node takes the union of its children's
path sets. An AND node takes the cross product, one path from each child,
joined. The solver keeps only minimal sets, so a path that contains another
path is dropped. To order the controls it is greedy: pick the control that
closes the most open paths, remove them, repeat until none closes any. The
tree models the paths someone thought of. It does not list every path.

**The two checks.** `check_model.py` reads THREAT-MODEL.md by section. It finds
asset IDs in the table under `## Assets` and boundary IDs under `## Trust
boundaries`, so a new row is found under its own section and not by its
position in the file. It reads the model's data objects for asset IDs and tags
and its flows for TB IDs. `stale_check.sh` asks git for the names of the files
that changed between two refs, matches one regex per trigger, and then looks
for THREAT-MODEL.md or `threat-model/` in the same list.

**pytm's `--stale_days`.** For each path in `sourceFiles` and for the model
script, pytm takes the modification time and compares the two. The arithmetic
is `(src_mtime - tm_mtime).days` ([pytm `_stale`][pytm-tm]). When the model is
older than the source by the limit, it prints "This model is N days older
than" the file, which is the real alert. When the model is newer, it prints
the informational "only N days newer" line, and a negative difference of
under a day floors to -1, so a model a few seconds newer prints "only 1 days
newer". Because it reads clocks and not content, a fresh clone, where every
file has the same modification time, never fires the alert.

**The scores.** The `cvss` library's `CVSS4(vector).base_score` scores the
whole vector, so CVSS-B and CVSS-BE come from two vectors. Step 11 checks the
library against FIRST's examples first, then scores the flaw.

## Production notes

> **In production:** Keep one model per service. The team that owns the service
> owns its model, and the model is reviewed like code, in the same pull request
> as the change it describes. A model held by a central group falls behind the
> system.

> **In production:** Not every service needs a full model. Decide by what the
> service exposes and what it holds, and write the decision in the model's
> header so a reviewer can see why a service has the model it has. This chapter
> does not set the rule.

> **In production:** Put question 4 on the calendar as a recurring date or an
> event: each quarter, each release or each incident review. A question with no
> date is the one nobody asks. The diff check answers part of it. The rest
> needs a person to read the model.

> **In production:** pytm's default threats are a web-application list and not a
> list fitted to your system. Keep the ones that apply to an element, and write
> down why each one you drop does not.

> **In production:** A rating is an input to a decision, not the decision. CVSS
> is not risk. Risk needs how likely the threat is and what it would cost, and
> the model has to hold both. The three scores of step 11 are one flaw scored
> three ways, and none is the risk.

> **In production:** The pipeline that deploys the cluster belongs in the
> model too. It is covered in [18.08](08-the-pipeline-as-a-target.md). How
> scoring joins vulnerability ranking is covered in
> [18.04](04-vulnerability-management-at-scale.md), and the numbers a team
> reads each month in [18.03](03-maturity-drivers-and-metrics.md).

## Quick Reference

Secure forms only. Each command is from the lab run, except the `dot` line,
which is from the pytm README and was not run here.

- Install with hash-checking: `pip install --require-hashes --only-binary=:all:
  -r requirements.txt`, with the pytm wheel's SHA-256 checked first. pytm 1.4.1
  needs Python 3.11 or later, and Graphviz to draw.
- Dump the model: `python model.py --json out.json`.
- Draw it: `python model.py --dfd | dot -Tpng -o dfd.png`.
- Check the model against the document: `python threat-model/check_model.py
  THREAT-MODEL.md bookstore.json`.
- Check a diff: `bash threat-model/stale_check.sh BASE HEAD`.
- File triggers: `40-services`, `50-ingress`, `51-gateway`;
  `05-serviceaccounts-rbac`; `12-redis`, `13-rabbitmq`, `16-db-credentials`,
  `20-postgres`; `app/*/Dockerfile`, `go.mod`. A person raises a registry
  entry and an incident.
- Asset tag: `C:H I:M A:L`, with H, M and L the FIPS 199 levels.
- OWASP risk bands for each factor: LOW 0 to <3, MEDIUM 3 to <6, HIGH 6 to 9.
- CVSS v4.0 bands: None 0.0, Low 0.1-3.9, Medium 4.0-6.9, High 7.0-8.9,
  Critical 9.0-10.0.
- Checklist for a new model:
  1. State the scope and the one asset that matters.
  2. List external entities, processes, stores and one flow per interaction.
  3. Name each trust boundary crossing, and tag each asset C, I, A.
  4. Run STRIDE per element, then per interaction on each crossing.
  5. Rate each threat with a reason, tree the top asset, assert only the
     controls you can point to.
  6. Keep the triggers and a diff check beside the model, with a date to reread.

## Test your understanding

> Try each before opening the answer drawer.

1. **Map the Manifesto's four questions onto 00.08's four items. Which question
   had no step, and what answers it now?**
    <details><summary>Show answer</summary>

    The first question maps to the four items: assets, actors, trust boundaries
    and entry points. The second maps to the STRIDE table, and the third to its
    Control column. The fourth, "did we do a good enough job?", had no step. The
    reread triggers, the diff against THREAT-MODEL.md and a second reader who
    reproduces a rating answer it now.

    </details>

2. **STRIDE per element asked 40 questions of the reviews diagram. Why is E
   never asked of reviews-db, and what does per interaction change?**
    <details><summary>Show answer</summary>

    reviews-db is a data store. It holds data and runs at no privilege level,
    so elevation of privilege does not apply. Per interaction changes the
    unit to the (origin, destination, flow) tuple, and a mapping table picks the
    letters. The documentation calls that table too complex to use without a
    reference chart. The lab counts the five tuples and does not compute the
    questions.

    </details>

3. **The tree reports `automountServiceAccountToken: false` closes nothing more
   once five controls are in. Do you drop it?**
    <details><summary>Show answer</summary>

    No. The tree counts the paths someone thought of. The narrow Role closes L2
    AND L3 today, but a later change that widens the Role opens that path again,
    and the token field is what still stops L2. It is also part of the baseline,
    which the gates check on every workload.

    </details>

4. **Step 11 gave 9.3, 8.6 and 7.3 for one flaw. What changed, what did not, and
   why is none of them the risk?**
    <details><summary>Show answer</summary>

    The flaw and its base vector did not change, so the base score is 9.3. The
    environment did: who can reach the database, what data it holds and how much
    anyone depends on it. Those are the environmental metrics, and they give
    8.6 and 7.3. A CVSS score is a severity relative to other vulnerabilities,
    and the specification says it is an input to a process that weighs other
    factors. Likelihood and the value of the asset are not in the vector.

    </details>

5. **Seven flags took 25 findings off the model. What verified them?**
    <details><summary>Show answer</summary>

    Nothing inside the model. pytm accepts the assertions and drops the
    findings. The gates verify what a manifest or the cluster can show, and a
    reviewer confirms that `validatesInput = True` is backed by code that
    validates input. A count that falls after a flag is set tells you the model
    changed, not that the system did.

    </details>

6. **Step 16 passed because the review date moved. What would make the check
   mean "reread", and what can only a person do?**
    <details><summary>Show answer</summary>

    The check sees only that the model file is in the diff, and a date can move
    without anyone reading anything. A person must read the changed model
    against the trigger that fired and sign the review. The script can confirm
    the file changed and name the trigger, but it cannot confirm the new text
    covers the change.

    </details>

7. **In step 17, `--stale_days 1` printed "is only 1 days newer". Is that a
   stale alert, and what does a clone do to the real one?**
    <details><summary>Show answer</summary>

    It is not an alert. It is pytm's message for a model newer than its source.
    The lab copied the model into the clone after checkout, so it was a few
    seconds newer, and the floor of a negative sub-day difference gave "1
    days". The real alert is "This model is N days older than" a file. A clone
    stamps every file with one time, so that alert never fires and a stale model
    passes unseen. The diff check reads what changed, and is the one to
    trust.

    </details>

## Further reading

- [Threat Modeling Manifesto][manifesto]: the four questions and the definition.
- [OWASP Threat Modeling Cheat Sheet][owasp-cs]: the system model, STRIDE,
  ranking and attack trees on one page.
- Adam Shostack, *Threat Modeling: Designing for Security* (Wiley, 2014), cited
  in [00.08][ch0008].
- Larry Osterman's posts: [what STRIDE has to do with threat
  modeling][ms-stride] and [STRIDE per element][ms-per-element].
- Bruce Schneier, "Attack Trees", *Dr. Dobb's Journal*, December 1999:
  [schneier.com][schneier].
- FIRST, CVSS v4.0 [specification][cvss-spec] and [examples][cvss-examples].
- [OWASP Risk Rating Methodology][owasp-rrm].
- [FIPS 199][fips199], the security categorisation standard.
- [pytm][pytm], the library the lab uses.
- [Threagile][threagile] and [OWASP Threat Dragon][threat-dragon]. Cited, not
  run.
- [PASTA chapter][pasta], the seven stages.

[ch0008]: ../00-foundations/08-security-foundations.md
[ch0501]: ../05-security/01-authn-authz-rbac.md
[ch0503]: ../05-security/03-supply-chain.md
[ch0504]: ../05-security/04-secrets-and-cluster-hardening.md
[ch0507]: ../05-security/07-admission-control-and-policy-as-code.md
[ch0509]: ../05-security/09-running-security-on-a-platform-team.md
[ch0509-habit]: ../05-security/09-running-security-on-a-platform-team.md#threat-modelling-as-a-habit
[ch0206]: ../02-networking/06-network-policies.md
[baseline]: ../01-core-workloads/01-pods.md#baseline
[tm-md]: ../examples/bookstore/THREAT-MODEL.md
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48636508822
[manifesto]: https://www.threatmodelingmanifesto.org/
[owasp-cs]: https://cheatsheetseries.owasp.org/cheatsheets/Threat_Modeling_Cheat_Sheet.html
[owasp-rrm]: https://owasp.org/www-community/OWASP_Risk_Rating_Methodology
[ms-stride]: https://learn.microsoft.com/en-us/archive/blogs/larryosterman/threat-modeling-again-what-does-stride-have-to-do-with-threat-modeling
[ms-per-element]: https://learn.microsoft.com/en-us/archive/blogs/larryosterman/threat-modeling-again-stride-per-element
[leblanc]: https://learn.microsoft.com/en-us/archive/blogs/david_leblanc/dreadful
[dread]: https://shostack.org/blog/tmt-the-dread-pirates/
[arxiv]: https://arxiv.org/abs/2208.01524
[fips199]: https://csrc.nist.gov/pubs/fips/199/final
[schneier]: https://www.schneier.com/academic/archives/1999/12/attack_trees.html
[cvss-spec]: https://www.first.org/cvss/v4-0/specification-document
[cvss-examples]: https://www.first.org/cvss/examples
[cvss-pypi]: https://pypi.org/project/cvss/3.6/
[pasta]: https://research.cs.wisc.edu/mist/SoftwareSecurityCourse/Chapters/08-PASTA-Threat-Modeling.pdf
[pytm]: https://github.com/OWASP/pytm
[pytm-release]: https://github.com/OWASP/pytm/releases/tag/v1.4.1
[pytm-readme]: https://github.com/OWASP/pytm/blob/v1.4.1/README.md
[pytm-tm]: https://github.com/OWASP/pytm/blob/v1.4.1/pytm/tm.py
[pytm-threats]: https://github.com/OWASP/pytm/blob/v1.4.1/pytm/threatlib/threats.json
[threagile]: https://github.com/Threagile/threagile
[threat-dragon]: https://owasp.org/www-project-threat-dragon/
[pip-secure]: https://pip.pypa.io/en/stable/topics/secure-installs/
