# Detection engineering and response drills

> A runtime detection is a piece of code with a test, a route and a cost. The
> lab writes Falco rules from scratch, maps each to an ATT&CK technique,
> detects one atomic action per technique inside a Pod, lets Falco Talon cut
> a Pod's egress, shows Tetragon killing a read that Falco only reports, and
> times a game day from attack to recovery.

**Estimated time:** ~40 min read · ~15 min hands-on (the lab is scripted and
took about 7 minutes on a runner)

**Lab tier:** A, a kind cluster. Run it only against a cluster you own. The
lab needs a Linux host or runner with a kernel that has BTF, because Falco and
Tetragon load eBPF programs and a kind node shares the host's kernel. A Mac or
Docker Desktop VM is not the tested setup, and the lab ran on a runner. The
script refuses to start if a `p18-12-*` namespace or the cluster-wide Tetragon
CRD `tracingpolicies.cilium.io` is already there, because its cleanup deletes
both.

**Prerequisites:**
[Part 05 ch.08][p-05-08]: audit logs, Falco and the incident runbook this
chapter drills · [Part 15 ch.10][p-15-10]: paging and on-call ·
[Part 14 ch.13][p-14-13]: runtime defense on a managed cluster ·
[Part 05 ch.02](../05-security/02-pod-security.md): the baseline's fields and
the `restricted` level every lab namespace but two carries ·
[Part 02 ch.06](../02-networking/06-network-policies.md): NetworkPolicy, which
Talon writes ·
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md): the
exception registry the two agent namespaces use ·
[Part 00 ch.07](../00-foundations/07-local-cluster-setup.md): a kind cluster

**You'll know after this:**

- write a detection rule with lists, macros, a priority and an ATT&CK tag, and
  check that it compiles with `falco -V`
- say which technique each rule covers and which it does not, from a coverage
  matrix built by running one atomic action per technique
- measure the noise a default ruleset makes before any attack, and pick page,
  log or drop for each rule
- say what Falco Talon changes in a cluster, why its default egress allow-list
  defeats isolation, and what an isolation on a false positive costs
- say what Tetragon's Sigkill does that Falco cannot, and what it does not
  guarantee
- run a timed drill and report MTTD, the time to containment and the time to
  a responder-verified quarantine from one measured sample, with the evidence
  hashed before the Pod is deleted

<!-- tags: security, devsecops, detection-engineering, falco, falco-talon, tetragon, stratus-red-team, mitre-attack, incident-response, game-day -->

## Why this exists

Part 05 ch.08 gave the guide audit logs, a Falco install and a runbook for an
incident. It did not show that any of them works on the day it is needed.
Three gaps remain on a running cluster:

- a rule nobody has tested, so it either never fires or fires on every deploy
- an alert nobody has routed, so it lands in a log that no one reads during an
  incident
- a response nobody has drilled, so the first time anyone reads the runbook is
  during the incident it was written for

[NIST SP 800-61 Rev. 3](https://csrc.nist.gov/pubs/sp/800/61/r3/final) is the
reference for the response side of this chapter. It was published as final in
April 2025, supersedes Rev. 2 (2012), and is written as a community profile of
CSF 2.0. The chapter borrows its vocabulary: the drill's timeline labels each
event Detect, Respond or Recover, the CSF 2.0 function names.

Treat a detection as code. It has a test that replays a recorded event, a
route that puts the alert in front of a person or a system, and a cost in
noise and in engineer time. A rule with no test is a guess, and a rule with no
route is a log line.

The lab runs a few steps that look like an attack, and it keeps them harmless:

- The steps run in namespaces named `p18-12-*`, which the lab creates and
  deletes. Nothing reaches a cloud account.
- The "miner" is a copy of BusyBox named `xmrig`. It mines nothing. Its only
  job is to give Falco a process name to match.
- The pool is a Pod that listens on a port. The ServiceAccount token is read
  inside its own Pod and only its length is printed.
- The decoy credentials file holds a made-up string.

The lab checks its own claims, and the chapter reports each result as the
transcript shows it. The audit-event rules were replayed twice: eleven
hand-written events through each version of the rules, and the real audit log
of a throwaway cluster. The runtime rules got negative tests, and a
non-blocking connect showed a gap in the pool rule that the chapter then
closes. Where something stayed out of reach, [Cited, not run](#cited-not-run)
says so.

## Mental model

Every detection in this chapter passes through the same five stages. Each one
leaves a record, and each one can fail without the others noticing:

- **Source.** An event from the kernel, a syscall that Falco watches, or an
  event from the API server, an entry in the audit log.
- **Rule.** A condition over the event's fields, with an output, a priority
  and tags. The tags carry the ATT&CK technique ID, so a rule can be read
  against the threat model. The basic form needs five fields: `rule`, `desc`,
  `condition`, `output` and `priority` ([Falco rule
  basics](https://falco.org/docs/concepts/rules/basic-elements/)).
- **Route.** Where the alert goes: a page, a log line, or nowhere.
  Falcosidekick does the routing in this lab, and it sends the alert on to
  Talon as well.
- **Action.** Something that changes the cluster or the process. Falco Talon
  acts in the cluster, after the alert. Tetragon acts in the kernel.
- **Measurement.** Numbers from the drill's own timestamps. MTTD is the time
  from attack start to alert. MTTR is the time from alert to contained, and
  you must say what counts as contained: the first control that cut the
  attacker off, or the moment a responder confirmed it. The lab's drill has
  both, 0.20 s apart from 20.43 s (see Part 8). Write them down from the run,
  not from memory.

The three tools differ in when they act, and that difference matters more than
any other in this chapter:

- Falco detects and does not stop. It reports the event and leaves the process
  running.
- Talon acts after the alert. It receives the Falco event through
  Falcosidekick and then runs its action, such as a NetworkPolicy that cuts a
  Pod's egress. The NetworkPolicy rules themselves are in [Part 02
  ch.06](../02-networking/06-network-policies.md).
- Tetragon acts in the kernel, in a hook on the call itself, with no alert
  travelling to a controller first. The upstream docs are careful about the
  limit. A Sigkill ends the process that made the call, but sending one "does
  not always stop the operation being performed by the process that triggered
  the operation" ([Tetragon enforcement][tg-enforce]). Stopping the operation
  needs the Override action, and Override works only on a kernel compiled with
  `CONFIG_BPF_KPROBE_OVERRIDE` ([Tetragon selectors][tg-selectors]).

Falco only reports. Talon and Tetragon are the two parts that change the
outcome, and Talon's change comes after the alert.

A drill runs the whole loop once, on purpose, with a responder in the seat. In
the lab the responder is a script, which the timeline says. The drill starts
from an action that looks like an attack, waits for the alert, follows the
runbook from [Part 05 ch.08][p-05-08], and records the times. The record is
the point. A drill that ends without a timeline has not shown that the next
incident will be detected or contained.

## Threats and controls

The threats here are the techniques the lab detects. The first column is the
ATT&CK technique, and the control column names the rule or action this chapter
teaches. The last column says where the topic goes deeper.

| Technique | Threat in a cluster | Control this chapter teaches | Where it goes deeper |
|---|---|---|---|
| [T1609 Container Administration Command](https://attack.mitre.org/techniques/T1609/) | Commands run inside a running container through its administration path | Two audit rules on the exec request, split by identity | [Part 14 ch.13][p-14-13] |
| [T1610 Deploy Container](https://attack.mitre.org/techniques/T1610/) | A new container started in the cluster, such as a miner image | An audit rule on the privileged Pod request | [Part 05 ch.07](../05-security/07-admission-control-and-policy-as-code.md) |
| [T1611 Escape to Host](https://attack.mitre.org/techniques/T1611/) | A container that reaches the node's own processes, files or namespaces | Pod Security `restricted` refuses the fields that allow it. The same audit rule carries the tag | [Part 05 ch.02](../05-security/02-pod-security.md) |
| [T1552.001 Credentials In Files](https://attack.mitre.org/techniques/T1552/001/) | A credential read from a file inside a Pod | A Falco rule on a decoy file, and a Tetragon policy that kills the reader | [Part 05 ch.08][p-05-08] |
| [T1552.007 Container API](https://attack.mitre.org/techniques/T1552/007/) | A ServiceAccount token or a Secret read through the API | A Falco rule on the token file, and two audit rules on Secret reads, all run. RBAC limiting who may read | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| [T1496.001 Compute Hijacking](https://attack.mitre.org/techniques/T1496/001/) | A process that uses a node's CPU for work the owner did not start | Falco rules on the process name and on the pool connection, and a Talon rule that cuts egress. A CPU limit or quota ([Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md)) caps what a miner can take. The baseline's memory limit does not, and the baseline sets no CPU limit | [Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md) |
| [T1098.006 Additional Container Cluster Roles](https://attack.mitre.org/techniques/T1098/006/) | A binding or role added to widen what a ServiceAccount can do | An audit rule on cluster-admin and wildcard grants | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| [T1059.004 Unix Shell](https://attack.mitre.org/techniques/T1059/004/) | A shell started inside a container | A Falco rule on the shell spawn, and a Talon rule that isolates the Pod | [Part 14 ch.13][p-14-13] |

Read the T1059.004 row with care. The ATT&CK page for that technique lists
Linux, macOS, ESXi and network devices. It does not list Containers. The lab
maps the Linux shell that runs inside a container to it by analogy, not by a
listing on the page.

A rule's technique tag says what the rule is meant to catch. It does not prove
the rule catches the technique. The proof is an atomic action that fires it,
and the coverage matrix in Part 4 records which ones did.

The controls depend on their matches. A Talon rule that isolates a Pod is only
as good as its match: the lab's naive rule isolates on any shell, so a
legitimate Pod in that namespace is isolated too, and Part 6 shows that case.
A Tetragon policy applies to one namespace through a
`TracingPolicyNamespaced`, which applies only to the Pods of its own namespace
([Tetragon k8s filtering][tg-filter]).

## Diagrams

Falco reports, Falcosidekick routes, and Talon acts on the alert. The diagram
below shows that path. The pager stand-in takes the place of a real paging
service in the lab.

```mermaid
flowchart LR
  K[Kernel syscalls] --> F[Falco]
  A[API server audit log] --> F
  F -->|alert| S[Falcosidekick]
  S -->|pager output| P[Pager stand-in]
  S -->|talon output| T[Falco Talon]
  T -->|NetworkPolicy, egress| N[Suspect Pod]
```

Falcosidekick's `talon` output takes an address and a minimum priority. Its
`debug` setting prints each payload, which is useful when a rule fires and the
route does not ([Falcosidekick config example][sidekick-config]). Talon's
documented way to connect is the Talon service address ([Falco Talon and
Falcosidekick][talon-sidekick]). In the lab the audit-log arrow is an offline
replay: the Falco in the runtime stack is not given the k8saudit plugin, so it
reads system calls only, and the audit rules run in a separate Falco that
reads a file.

Tetragon works on a different path. A policy hooks a kernel function, and the
hook runs on the call of any process it matches. The policy either reports or
enforces. A blocked read returns `command terminated with exit code 137`
([Tetragon enforcement guide][tg-enforce-gs]).

```mermaid
flowchart TB
  U[Process makes a read call] --> H[Kernel hook from the TracingPolicy]
  H --> D{Policy matches?}
  D -->|no| OK[Call proceeds]
  D -->|yes, report only| E[Event exported by Tetragon]
  D -->|yes, enforce| X[Sigkill, or Override in the kernel]
  X --> Z[Process ends, or the call is refused]
```

Falco sees the same read and reports it, but nothing in its path stops the
process. The difference between the two paths is the lab's central exercise:
the same read in a watched namespace is reported and completes, and the same
read in the guarded namespace is reported and the reader is killed.

The drill's timeline is at the end of Part 8, with each event, its time after
the attack starts and its NIST CSF 2.0 function. The numbers come from one
run, and your own drill will produce its own.

## Writing a detection

A detection is a rule file. It reads events, decides which ones matter, and
says how urgent each match is. The lab writes two rule files. The first reads
Kubernetes audit events, the record the API server writes for each request.
The second reads system calls made inside containers. Both use Falco's rule
format, so one review covers both.

This section shows rules, not alerts. A rule is text you can review and test.
An alert is what Falco prints when a rule matches a real event. Part 05 ch.08
covers the audit and detection habits, and this chapter does not repeat them
([05.08][p-05-08]).

Each detection has four parts. You should be able to point to each one in a
rule before you ship it:

- **Intent.** The `desc` line says what the rule is for, in one sentence.
- **Condition.** The event fields that make the intent true. Lists and macros
  keep it short and make each exception visible.
- **Priority and tags.** Priority says how urgent a match is. Tags say which
  ATT&CK technique the rule answers.
- **A negative test.** An event that must not match, kept next to the rule.
  Without one, nobody knows what the rule does to normal traffic.

The rule text here is copied from the lab's
[transcript](../examples/security-lab/evidence/18-12.txt), steps 4, 5, 7 and
15. `<tmp>` in a path stands for the lab's temporary directory.

### Lists, macros, priority and tags

A rule file is a list of YAML entries. Each entry is a `list`, a `macro` or a
`rule`. A `list` holds values, such as identities, namespaces, shells and
ports. A `macro` names a condition that several rules reuse. A list filters
nothing by itself; a rule has to use it in a condition. The [basic
elements](https://falco.org/docs/concepts/rules/basic-elements/) page lists
the fields. Five are required: `rule`, `desc`, `condition`, `output` and
`priority`. `exceptions`, `enabled`, `tags` and `source` are optional.

The syscall file from step 15 defines its own lists and macros and uses none
from the default ruleset, so it loads on its own. Its header says so. The
default macros, such as `container` and `spawned_process`, are listed in the
[default macros reference][macros]. The lists and macros from step 15 are
below. The rules are left out; lines marked `# ...` are skipped.

```bash
cat "<tmp>/p1812.uj7rfC/syscall-rules.yaml"
```

<!-- gate: output -->
```
# Detection rules for system calls inside containers. Written for chapter 18.12.
# They use no macro or list from the default ruleset, so they load on their own.
- list: p1812_app_namespaces
  items: [p18-12-app, p18-12-guarded, p18-12-naive]

- list: p1812_shells
  items: [sh, ash, bash, dash]

- list: p1812_miner_names
  items: [xmrig, minerd, cpuminer, cgminer, ethminer]

- list: p1812_pool_ports
  items: [3333, 4444, 5555, 7777, 14444]

# Programs that may read the ServiceAccount token. The list is the allowlist a
# team writes for its own workload; here it names one program that never runs.
- list: p1812_token_readers
  items: [app-client]

- macro: p1812_exec
  condition: (evt.type in (execve, execveat))

- macro: p1812_open_read
  condition: (evt.type in (open, openat, openat2) and evt.is_open_read=true and fd.typechar='f' and fd.num>=0)

# The first version of this macro tested evt.rawres>=0 only, which a blocking
# connect satisfies and a non-blocking one does not: its connect returns
# EINPROGRESS (a negative result) while the handshake finishes. Falco's default
# outbound macro accepts both, and so does this one now.
- macro: p1812_outbound_blocking_only
  condition: (evt.type=connect and (fd.typechar=4 or fd.typechar=6) and evt.rawres>=0)

- macro: p1812_outbound
  condition: (evt.type=connect and (fd.typechar=4 or fd.typechar=6) and (evt.rawres>=0 or evt.res=EINPROGRESS))

- macro: p1812_in_app
  condition: (container.id != host and k8s.ns.name in (p1812_app_namespaces))

# ...
```

Priorities run from EMERGENCY down to DEBUG: EMERGENCY, ALERT, CRITICAL,
ERROR, WARNING, NOTICE, INFORMATIONAL, DEBUG ([rule
basics](https://falco.org/docs/concepts/rules/basic-elements/)). The
`priority` setting in [falco.yaml][config] is a floor. Falco loads and runs
only rules at that level or more severe, so a rule below it never evaluates.
The default is `debug`, which keeps every rule. The lab sets `notice`, so its
INFORMATIONAL hunt rule never becomes an alert. The lab's Falco config also
sets `rule_matching` to `all`. The default, `first`, stops at the first rule
that matches an event, which can shadow a later rule. With `all`, an event
that matches two rules fires both.

Falco's own rules tag each entry with a `mitre_<tactic>` word and the
technique ID. The
[falcosecurity/rules](https://github.com/falcosecurity/rules) repository shows
the pattern in `falco_rules.yaml`, for example `mitre_credential_access,
T1555`. The lab follows it and adds `p18-12`, so a search finds its own rules.
The audit rules set `source: k8s_audit`, which selects the k8saudit plugin's
events. The syscall rules leave `source` out. Neither file uses `evt.dir`.

### The audit rules

Step 4 wrote the audit rules from scratch. They match API requests, not
processes, so they need the k8saudit plugin. The file begins with
`required_engine_version: 15`, the engine version the k8saudit ruleset for
plugin 0.18.0 declares. It has three lists, six macros and six rules. Read it
in that order.

```bash
cat "<tmp>/p1812.uj7rfC/falco-audit/rules-v1.yaml"
```

<!-- gate: output -->
```
# Detection rules for Kubernetes audit events. Written for chapter 18.12.
# Every rule carries its ATT&CK technique ID as a tag.
- required_engine_version: 15

# Identities that may read Secrets. A real list is owned by the team that owns
# the workload, and a change to it goes through review.
- list: p1812_secret_readers
  items:
    - "system:serviceaccount:p18-12-aud:app-config"

# Cluster components that list Secrets across all namespaces as part of normal work.
- list: p1812_cluster_listers
  items:
    - "system:apiserver"
    - "system:kube-controller-manager"
    - "system:kube-scheduler"

# The identity that creates the cluster's own RBAC when it is built.
- list: p1812_bootstrap_users
  items:
    - "system:apiserver"
    - "kubernetes-super-admin"
    - "system:kube-controller-manager"

- macro: p1812_complete
  condition: ka.stage=ResponseComplete

- macro: p1812_started
  condition: ka.stage=ResponseStarted

- macro: p1812_workload_identity
  condition: ka.user.name startswith "system:serviceaccount:"

- macro: p1812_exec_request
  condition: (ka.target.resource=pods and ka.target.subresource in (exec, attach))

- macro: p1812_privileged_request
  condition: >
    (ka.req.pod.containers.privileged intersects (true) or
     ka.req.pod.initContainers.privileged intersects (true) or
     ka.req.pod.ephemeralContainers.privileged intersects (true))

- macro: p1812_rbac_escalation
  condition: >
    ((ka.target.resource in (clusterrolebindings, rolebindings) and ka.req.binding.role=cluster-admin) or
     (ka.target.resource in (clusterroles, roles) and
      (ka.req.role.rules.verbs intersects ("*") or ka.req.role.rules.resources intersects ("*"))))

- rule: P1812 Exec into pod by a workload identity
  desc: A ServiceAccount opened a shell or ran a command in a Pod. People exec; workloads should not.
  condition: p1812_started and p1812_exec_request and p1812_workload_identity
  output: >-
    P1812 Exec into pod by a workload identity (user=%ka.user.name pod=%ka.target.name
    ns=%ka.target.namespace command=%ka.uri.param[command] auditid=%ka.auditid)
  priority: WARNING
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1609]

- rule: P1812 Exec into pod by a person
  desc: A person or a tool without a workload identity opened a shell or ran a command in a Pod.
  condition: p1812_started and p1812_exec_request and not p1812_workload_identity
  output: >-
    P1812 Exec into pod by a person (user=%ka.user.name pod=%ka.target.name
    ns=%ka.target.namespace command=%ka.uri.param[command] auditid=%ka.auditid)
  priority: NOTICE
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1609]

- rule: P1812 Secret read by an unlisted workload identity
  desc: A ServiceAccount that is not on the reader list read a Secret.
  condition: >
    p1812_complete and ka.target.resource=secrets and ka.verb in (get, list)
    and p1812_workload_identity and not ka.user.name in (p1812_secret_readers)
  output: >-
    P1812 Secret read by an unlisted workload identity (user=%ka.user.name secret=%ka.target.name
    ns=%ka.target.namespace verb=%ka.verb resp=%ka.response.code auditid=%ka.auditid)
  priority: WARNING
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_credential_access, T1552.007]

- rule: P1812 Secrets listed across all namespaces
  desc: One request listed every Secret in the cluster. Few components do that.
  condition: >
    p1812_complete and ka.target.resource=secrets and ka.verb=list
    and not ka.target.namespace exists and not ka.user.name in (p1812_cluster_listers)
  output: >-
    P1812 Secrets listed across all namespaces (user=%ka.user.name resp=%ka.response.code
    agent=%ka.useragent auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_credential_access, T1552.007]

- rule: P1812 RBAC grants cluster-admin or a wildcard
  desc: A binding to cluster-admin, or a role with a wildcard verb or resource, was written.
  condition: >
    p1812_complete and ka.verb in (create, update, patch) and p1812_rbac_escalation
    and not ka.user.name in (p1812_bootstrap_users)
  output: >-
    P1812 RBAC grants cluster-admin or a wildcard (user=%ka.user.name object=%ka.target.name
    kind=%ka.target.resource subjects=%ka.req.binding.subjects resp=%ka.response.code auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_persistence, T1098.006]

- rule: P1812 Privileged pod requested
  desc: A request for a Pod with a privileged container, whether or not admission accepted it.
  condition: >
    p1812_complete and ka.verb=create and ka.target.resource=pods and not ka.target.subresource exists
    and p1812_privileged_request and not ka.target.namespace=kube-system
  output: >-
    P1812 Privileged pod requested (user=%ka.user.name pod=%ka.target.name ns=%ka.target.namespace
    images=%ka.req.pod.containers.image resp=%ka.response.code auditid=%ka.auditid)
  priority: CRITICAL
  source: k8s_audit
  tags: [p18-12, k8s_audit, mitre_execution, T1610, T1611]
```

A few choices are worth checking against your own cluster:

- `p1812_complete` matches `ResponseComplete`, so a request is judged once,
  with its response code. The two exec rules use `p1812_started` instead, so
  they fire when a session opens. An exec session can run for a long time.
- `p1812_secret_readers` is the one list with an owner. The comment says the
  workload's team owns it and a change goes through review. The other two
  lists name cluster components: one lists Secrets as normal work, and one
  builds the cluster's RBAC at setup.
- The privileged-pod rule skips `kube-system`. That is a blind spot. It is
  acceptable only if that namespace has its own review. Write the skip into
  the rule's negative test, or remove it.

Step 5 runs the file through `falco -V` with the k8saudit plugin loaded. The
image is pinned by digest. The command and its whole output are:

```bash
docker run --rm --entrypoint falco -v "<tmp>/p1812.uj7rfC/falco-audit:/w:ro" "docker.io/falcosecurity/falco:0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e" -c /w/falco.yaml -V /w/rules.yaml 2>&1 | sed -E "s/@([0-9])/ \1/g"
```

<!-- gate: output -->
```
Sat Dec 12 04:03:25 2026: Falco version: 0.45.2 (x86_64)
Sat Dec 12 04:03:25 2026: Falco initialized with configuration files:
Sat Dec 12 04:03:25 2026:    /w/falco.yaml | schema validation: ok
Sat Dec 12 04:03:25 2026: [libs]: Cannot read host init process proc root: 2
Sat Dec 12 04:03:25 2026: Loaded plugin 'k8saudit 0.18.0' from file /w/plugins/libk8saudit.so
Sat Dec 12 04:03:25 2026: Loaded plugin 'json 0.7.4' from file /w/plugins/libjson.so
Sat Dec 12 04:03:25 2026: [libs]: Cannot read host init process proc root: 2
Sat Dec 12 04:03:25 2026: [libs]: Cannot read host init process proc root: 2
Sat Dec 12 04:03:25 2026: Validating rules file(s):
Sat Dec 12 04:03:25 2026:    /w/rules.yaml
{"falco_load_results":[{"errors":[],"name":"/w/rules.yaml","schema_valid":true,"schema_warnings":[],"successful":true,"warnings":[]}]}
```

`-V` validates the rules file against the configuration and the plugins the
run loads. The last line reports `schema_valid` true, `successful` true, and
empty `errors` and `warnings`. It does not check that any rule fires. A rule
can load cleanly and never match an event. Whether a rule fires is what a
replay is for. Steps 6 and 7 replay the audit rules, below, and Part 4 does
the same for the syscall rules.

The rules carry a technique tag and a tactic tag. They do not carry an owner
field, and the lab's file does not have one either. Add one, in the tags or a
comment, before a rule ships.

### Tuning with an exception

The v1 rule that matters is `P1812 Secret read by an unlisted workload
identity`, at WARNING. It fires when a ServiceAccount not on
`p1812_secret_readers` reads a Secret. The false positive is a sync job. Its
identity, `system:serviceaccount:p18-12-aud:builder-sync`, reads Secrets in
its own namespace, which is expected. The fix is the exception in the diff
from step 7.

Adding the job to `p1812_secret_readers` would cover it in every namespace. An
exception keyed on identity and namespace covers only that identity in that
namespace, so a copy of the job reading Secrets elsewhere still alerts.

```bash
diff "<tmp>/p1812.uj7rfC/falco-audit/rules-v1.yaml" "<tmp>/p1812.uj7rfC/falco-audit/rules-v2.yaml"
```

<!-- gate: output -->
```diff
76a77,82
>   exceptions:
>     - name: sync_job
>       fields: [ka.user.name, ka.target.namespace]
>       comps: [=, =]
>       values:
>         - ["system:serviceaccount:p18-12-aud:builder-sync", "p18-12-aud"]
```

The exception reads as follows:

- `name` gives it a name, `sync_job`, that a reviewer sees in the file.
- `fields` lists the event fields to compare: `ka.user.name` and
  `ka.target.namespace`.
- `comps` gives the comparison for each field, in the same order. Both are
  `=`.
- `values` holds one tuple. Each inner list has one value per field, in the
  same order. An event is excepted when its fields match the tuple.

The rule keeps its `priority`, `source` and `tags`. Only the matching changes.

**The unit test.** The lab wrote a test for this change in steps 6 and 7 of
the transcript. Each case is one hand-written audit event, written as a JSON
object, with the rule it must fire or `-` for silence. The k8saudit plugin
reads the file, which [it reads once from a plain path][k8saudit], and the
test compares each alert with the expected verdict. It replays eleven events
through rules v1, then thirteen through rules v2. The thirteen are the eleven
plus two for the exception: `t12`, the `builder-sync` read in its own
namespace, which must stay silent, and `t13`, the same identity reading in
another namespace, which must still alert. The
silent cases need care, because a replay that fails to start also produces no
alerts, and `-` would then pass every time. Earlier recordings of the lab
showed it: a replay that fails to start prints no alerts, and the `-` rows
pass on nothing. This run replayed seven alerts for v1, so the silent rows
passed on events Falco read.

<!-- gate: output -->
```
events replayed: 11, alerts: 7
id   expected                                             got                                                  verdict
t01  P1812 Exec into pod by a workload identity           P1812 Exec into pod by a workload identity           PASS
t02  P1812 Exec into pod by a person                      P1812 Exec into pod by a person                      PASS
t03  P1812 Secret read by an unlisted workload identity   P1812 Secret read by an unlisted workload identity   PASS
t04  -                                                    -                                                    PASS
t05  P1812 Secrets listed across all namespaces           P1812 Secrets listed across all namespaces           PASS
t06  -                                                    -                                                    PASS
t07  P1812 RBAC grants cluster-admin or a wildcard        P1812 RBAC grants cluster-admin or a wildcard        PASS
t08  -                                                    -                                                    PASS
t09  P1812 RBAC grants cluster-admin or a wildcard        P1812 RBAC grants cluster-admin or a wildcard        PASS
t10  P1812 Privileged pod requested                       P1812 Privileged pod requested                       PASS
t11  -                                                    -                                                    PASS

unit test, rules v1: 11 passed, 0 failed
check ok: every audit-rule unit case passes
```

The same test against rules v2 adds the two exception cases, `t12` and `t13`:

<!-- gate: output -->
```
# ...
t11  -                                                    -                                                    PASS
t12  -                                                    -                                                    PASS
t13  P1812 Secret read by an unlisted workload identity   P1812 Secret read by an unlisted workload identity   PASS

unit test, rules v2: 13 passed, 0 failed
check ok: the tuned rules pass all thirteen cases
```

Two things are shown: v1 fires where it should, and v2 fires the same way
and stays silent on the excepted job, while the same identity in another
namespace still alerts. A hand-written event is a claim about what the API
server sends, and the next test is the real log. Part 2 below replays one.

An exception also needs an owner and an expiry or review date.

### Mapping to ATT&CK

Syscall rules see the process. Audit rules see the request. Where an ATT&CK
page does not name containers, the mapping is by analogy. The audit rules were
checked by step 5 for their schema, then replayed in steps 6, 7 and 12.
ATT&CK content is v20.1, as shown on the site footer when checked on
2026-12-11.

Syscall rules (step 15):

- [T1059.004](https://attack.mitre.org/techniques/T1059/004/) Unix Shell,
  Execution. The page lists Linux, macOS, ESXi and network devices, not
  containers. The shell rule maps by analogy: a shell in a container is a Unix
  shell.
- [T1552.007](https://attack.mitre.org/techniques/T1552/007/) Container API,
  Credential Access. The token rule sees the token file opened inside the Pod.
  The tag is a judgment. Its allowlist, `p1812_token_readers`, is an exception
  mechanism, and step 22a tests it: a reader on the list stays silent, and an
  identical reader off the list alerts.
- [T1552.001](https://attack.mitre.org/techniques/T1552/001/) Credentials In
  Files, Credential Access. The canary rule.
- [T1496.001](https://attack.mitre.org/techniques/T1496/001/) Compute
  Hijacking, Impact. The miner and mining pool rules.

Audit rules (step 4, replayed in steps 6, 7 and 12):

- [T1609](https://attack.mitre.org/techniques/T1609/) Container Administration
  Command, Execution. The two exec rules.
- [T1552.007](https://attack.mitre.org/techniques/T1552/007/) Container API.
  The Secret read rule and the all-namespace list rule.
- [T1610](https://attack.mitre.org/techniques/T1610/) Deploy Container,
  Execution, and [T1611](https://attack.mitre.org/techniques/T1611/) Escape to
  Host. The privileged-pod rule carries both.
- [T1098.006](https://attack.mitre.org/techniques/T1098/006/) Additional
  Container Cluster Roles, Persistence and Privilege Escalation. The RBAC
  escalation rule.

Coverage is more than a tag. Before a rule counts as covered it needs four
things: an owner who answers for its false positives, a technique tag, a route
that gets the alert to someone, and a negative test. The lab's rules carry the
tag. The route is set outside the rule: step 18 of the transcript sends Falco
alerts through Falcosidekick to a pager stand-in and to Talon. The owner lives
in your review record. The negative test is in step 22a: it aims one test at
each syscall rule, and each must stay silent. Write one for every rule you
ship before you count it as covered.

Lists follow the same rule. `p1812_secret_readers` belongs to the workload's
team, and a change to it is a reviewed pull request, as is a change to a rule.

[macros]: https://falco.org/docs/reference/rules/default-macros/
[config]: https://github.com/falcosecurity/falco/blob/0.45.2/falco.yaml
[k8saudit]: https://github.com/falcosecurity/plugins/tree/main/plugins/k8saudit

## Hands-on: detect, respond, drill

**Run it with its script.** The blocks below show what
[labs/18-12.sh](../examples/security-lab/labs/18-12.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-12.sh`.
It needs a `kind-` context on a cluster you own.

The lab script has eight parts, and this section runs all of them as the
transcript recorded them. Part 2 builds a throwaway cluster whose API server
writes an audit log, and replays that log through the audit rules. Every tool
is pinned by version and digest, and each download is checked before it runs. A
Falco rule in the kernel sees an event, Falcosidekick routes the alert, and
Falco Talon acts on it.

### Lab header

- **Tier A.** A kind cluster of one node: kind v0.33.0, Kubernetes v1.37.0,
  kubectl v1.37.2 and Helm v3.22.1, on a GitHub Actions runner (Ubuntu 26.04.1
  LTS, kernel 7.0.0-1018-aws, 4 vCPU, about 15 GiB, Docker 29.4.2). **Run it
  only against a cluster you own.** The kind node's container name in the
  output is `bookstore-control-plane`, the name this guide gives its cluster.
- **Versions.** Falco 0.45.2 (chart 9.2.2, `modern_ebpf` driver),
  Falcosidekick 2.35.1, Falco Talon 0.3.0 (chart 0.5.1), Tetragon 1.8.0,
  falcoctl 0.14.3, the k8saudit plugin 0.18.0, the json plugin 0.7.4 and
  Stratus Red Team v2.38.2. Images and plugins are pinned by digest, the three
  charts are checked against the digest in their repository index, and Stratus
  against its published SHA-256.
- **Script and transcript.** `labs/18-12.sh` runs every step below, and
  `evidence/18-12.txt` is its recorded output, in `examples/security-lab/`.
  The run is [48928431492][run], and it took about 7 minutes. The transcript
  counts 59 checks passed and 0 failed. Nothing in it is edited by hand.
- **Cleanup.** The lab removes its Helm releases, the Tetragon CRDs and the
  `p18-12-*` namespaces, and the transcript ends with 0 namespaces left and 0
  matching ClusterRoles.
- **A kind node is a container.** It runs on the runner and shares the
  runner's kernel, so Falco and Tetragon see every container on that host.
- **What did not work the first time.** The lab needed seven runs. In run 1
  falcoctl could not create `/etc/falcoctl` as a non-root user, and the Talon
  chart refused an image tag that carries a digest (a label over 63 bytes). In
  run 2 Tetragon with `hostProcPath` set to `/procHost` stayed in
  `ContainerCreating` with a FailedMount. In run 4 the read was killed, but
  the check that Tetragon had logged the kill ran before the event reached its
  export, and the script now retries. Parts 3 and 5 explain each fix. The
  audit replay produced no alerts in any of the first six runs. In runs 1 and
  4 it could not load the k8saudit plugin, in runs 2 and 5 it lacked
  `/host/proc`, and in run 6 Docker rejected `--disable-source` because the
  helper put it before the image name. Run 7, the one this chapter shows, is
  the first where the replay ran, with the option moved after the image name. It also adds the negative tests of step 22a, the
  non-blocking connect of step 22b, the stand-alone quarantine test of step
  28a, and a `kubectl debug` capture read from the container log.

Output blocks are copied from the transcript line for line. A line reading `#
...` marks output left out. `<tmp>` is the temporary directory the script
makes, and the directory name after it is random.

### Part 1: tools pinned and rules compiled

Step 1 names the one context this run may touch, `kind-bookstore`, and records
the tool versions.

```bash
kubectl version --client | head -1; helm version --short; kind version; jq --version; docker version --format 'docker {{.Server.Version}}'
```

<!-- gate: output -->
```
Client Version: v1.37.2
v3.22.1+gd6c1a0e
kind v0.33.0 go1.26.7 linux/amd64
jq-1.8.1
docker 29.4.2
```

```bash
uname -r; kubectl config current-context; kubectl get nodes -o wide --no-headers | awk '{print $1, $2, $5}'
```

<!-- gate: output -->
```
7.0.0-1018-aws
kind-bookstore
bookstore-control-plane Ready v1.37.0
```

Step 2 downloads Stratus Red Team v2.38.2. The script compares the tarball's
SHA-256 with the release's `checksums.txt` and with the value pinned in the
script. Both match `2e2448f4...` for the Linux x86_64 build
[release][stratus-rel]. Stratus targets the default kubectl context and is
meant for a sandbox, so run it only against the throwaway cluster [getting
started][stratus-gs].

```bash
curl -fsSL -o "<tmp>/p1812.uj7rfC/dl/checksums.txt" "https://github.com/DataDog/stratus-red-team/releases/download/v2.38.2/checksums.txt" && curl -fsSL -o "<tmp>/p1812.uj7rfC/dl/stratus-red-team_Linux_x86_64.tar.gz" "https://github.com/DataDog/stratus-red-team/releases/download/v2.38.2/stratus-red-team_Linux_x86_64.tar.gz"
```

<!-- gate: output -->
```
2e2448f42dc5ab44aaef602ed2a8d9b7220a82f987d2a06620cf341a192873b4  stratus-red-team_Linux_x86_64.tar.gz
pinned in this script: 2e2448f42dc5ab44aaef602ed2a8d9b7220a82f987d2a06620cf341a192873b4  stratus-red-team_Linux_x86_64.tar.gz
downloaded file:       2e2448f42dc5ab44aaef602ed2a8d9b7220a82f987d2a06620cf341a192873b4  stratus-red-team_Linux_x86_64.tar.gz
```

<!-- gate: output -->
```
check ok: Stratus Red Team matches the pinned and the published SHA-256
```

```bash
stratus version; stratus list --platform kubernetes 2>&1 | head -20
```

<!-- gate: output -->
```
View the list of all available attack techniques at: https://stratus-red-team.cloud/attack-techniques/list/

+--------------------------------------------------+-----------------------------------------------------+------------+----------------------+
| TECHNIQUE ID                                     | TECHNIQUE NAME                                      | PLATFORM   | MITRE ATT&CK TACTIC  |
+--------------------------------------------------+-----------------------------------------------------+------------+----------------------+
| k8s.credential-access.dump-secrets               | Dump All Secrets                                    | kubernetes | Credential Access    |
| k8s.credential-access.steal-serviceaccount-token | Steal Pod Service Account Token                     | kubernetes | Credential Access    |
| k8s.persistence.create-admin-clusterrole         | Create Admin ClusterRole                            | kubernetes | Persistence          |
|                                                  |                                                     |            | Privilege Escalation |
| k8s.persistence.create-client-certificate        | Create Client Certificate Credential                | kubernetes | Persistence          |
| k8s.persistence.create-token                     | Create Long-Lived Token                             | kubernetes | Persistence          |
| k8s.privilege-escalation.hostpath-volume         | Container breakout via hostPath volume mount        | kubernetes | Privilege Escalation |
| k8s.privilege-escalation.nodes-proxy             | Privilege escalation through node/proxy permissions | kubernetes | Privilege Escalation |
| k8s.privilege-escalation.privileged-pod          | Run a Privileged Pod                                | kubernetes | Privilege Escalation |
+--------------------------------------------------+-----------------------------------------------------+------------+----------------------+
```

The list shows eight Kubernetes techniques, so Stratus is usable here. Its
documentation says `dump-secrets` and `create-admin-clusterrole` need no
warm-up [Kubernetes techniques][stratus-kt]. Stratus has no technique for the
in-Pod actions the lab needs (a shell, a canary file, a pool connection, a
miner), so those are short commands written by hand in Part 4. The two Stratus
techniques ran against the throwaway audit cluster of Part 2.

Step 3 checks the Falco plugins. They are OCI artifacts with no release files,
so the registry's published digest is the checksum. The k8saudit
[release][k8sa-rel] and json [release][json-rel] digests match the pinned
ones. Falco 0.45.2 and falcoctl 0.14.3 are pulled by digest too.

<!-- gate: output -->
```
ghcr.io/falcosecurity/plugins/plugin/k8saudit:0.18.0 published digest sha256:ca794b24fee51095579b63b4e8a57030de6e3a8489bcd11d1960aa26a021308f
  matches the digest pinned here
check ok: ghcr.io/falcosecurity/plugins/plugin/k8saudit:0.18.0 is the pinned artifact
ghcr.io/falcosecurity/plugins/plugin/json:0.7.4 published digest sha256:b867a72796552499e3212f5b7af51cbeb5587348041f72d6f2131c575f6fb312
  matches the digest pinned here
check ok: ghcr.io/falcosecurity/plugins/plugin/json:0.7.4 is the pinned artifact
```

```bash
docker pull -q "docker.io/falcosecurity/falco:0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e" && docker pull -q "docker.io/falcosecurity/falcoctl:0.14.3@sha256:2230fb4802aafe09455b58d38f8f1faedd8f09f042e9a18fffd397e63488c023"
```

<!-- gate: output -->
```
docker.io/falcosecurity/falco:0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e
docker.io/falcosecurity/falcoctl:0.14.3@sha256:2230fb4802aafe09455b58d38f8f1faedd8f09f042e9a18fffd397e63488c023
```

falcoctl installs the plugins into a directory. In run 1 it failed in Docker
with `mkdir /etc/falcoctl: permission denied`. It worked once the container
ran as root, which is the `--user 0:0` flag. That is root inside a throwaway
container that mounts one scratch directory and nothing else, on a runner that
is deleted afterwards. The command also names each artifact by digest.

```bash
docker run --rm --user 0:0 -v "<tmp>/p1812.uj7rfC/falco-audit/plugins:/plugins" "docker.io/falcosecurity/falcoctl:0.14.3@sha256:2230fb4802aafe09455b58d38f8f1faedd8f09f042e9a18fffd397e63488c023" artifact install "ghcr.io/falcosecurity/plugins/plugin/k8saudit:0.18.0@sha256:ca794b24fee51095579b63b4e8a57030de6e3a8489bcd11d1960aa26a021308f" "ghcr.io/falcosecurity/plugins/plugin/json:0.7.4@sha256:b867a72796552499e3212f5b7af51cbeb5587348041f72d6f2131c575f6fb312" --plugins-dir /plugins --rulesfiles-dir /plugins/rules 2>&1 | tail -8
ls "<tmp>/p1812.uj7rfC/falco-audit/plugins"
```

<!-- gate: output -->
```
2026-12-12 04:03:25 INFO  Extracting and installing artifact
                      ├ type: plugin
                      └ file: json-0.7.4-linux-x86_64.tar.gz
2026-12-12 04:03:25 INFO  Artifact successfully installed
                      ├ name: ghcr.io/falcosecurity/plugins/plugin/json@sha256:b867a72796552499e3212f5b7af51cbeb5587348041f72d6f2131c575f6fb312
                      ├ type: plugin
                      ├ digest: sha256:9f898f44312dd433ca507190e759277b34d7558cf4a378f97e9b46d705da5f72
                      └ directory: /plugins
```

<!-- gate: output -->
```
libjson.so
libk8saudit.so
```

Step 5 runs `falco -V` on the audit rules with both plugins loaded. Its
command and output are in [The audit rules](#the-audit-rules), and the last
line reports a valid schema and no errors. Steps 6 and 7 then replay
hand-written audit events through the rules, and their output is in [Tuning
with an exception](#tuning-with-an-exception).

### Part 2: the audit rules on a real API server

A hand-written event is only as good as the author's idea of what the API
server sends. Part 2 builds a second kind cluster, `p18-12-audit`, with an
audit policy and a log path on its API server (step 8). The kubeadm manifest
shows both flags:

<!-- gate: output -->
```
43:    - --audit-policy-file=/etc/kubernetes/policies/audit-policy.yaml
44:    - --audit-log-path=/var/log/kubernetes/kube-apiserver-audit.log
```

Then it runs one atomic action per audit technique, each tagged with its
ATT&CK ID. A victim namespace holds two ServiceAccounts, `builder` and `web`,
and a Secret (step 9). The `builder` identity runs a command in the Pod
(T1609) and reads the Secret (T1552.007). A binding gives `web` cluster-admin
(T1098.006). A privileged Pod request, which Pod Security refuses on
purpose, is still audited (T1610) (step 10). Stratus Red Team detonates
`dump-secrets` and `create-admin-clusterrole` against the same cluster (step
11), and `dump-secrets` reports that it dumped 2 secrets.

<!-- gate: output -->
```
2026/12/12 04:03:53 Attempting to dump secrets in all namespaces
2026/12/12 04:03:53 Successfully dumped 2 secrets from the cluster
```

Step 12 replays the log the API server wrote through the audit rules, and the
lab checks six detections.

<!-- gate: output -->
```
events in the audit log: 1630
alerts: 6
```

```bash
jq -r '[.priority, .rule, .output_fields["ka.user.name"], (.output_fields["ka.target.name"] // .output_fields["ka.target.namespace"] // "-")] | @tsv' "<tmp>/p1812.uj7rfC/falco-audit/audit-alerts.jsonl" | sort | uniq -c | sort -k2,2 -k1,1nr
```

<!-- gate: output -->
```
      1 Critical    P1812 Privileged pod requested  kubernetes-admin    p18-12-evil
      1 Critical    P1812 RBAC grants cluster-admin or a wildcard   kubernetes-admin    p18-12-web-admin
      1 Critical    P1812 RBAC grants cluster-admin or a wildcard   kubernetes-admin    stratus-red-team-clusterrole
      1 Critical    P1812 Secrets listed across all namespaces  kubernetes-admin    -
      1 Warning P1812 Exec into pod by a workload identity  system:serviceaccount:p18-12-aud:builder    web
      1 Warning P1812 Secret read by an unlisted workload identity  system:serviceaccount:p18-12-aud:builder    db
```

Six alerts came out of 1630 events, one for each action, and each names the
identity that made the request. The second `jq` command in the script looks
for any alert from a user that is neither `kubernetes-admin` nor a lab
identity, and it printed nothing, so no other identity fired a rule. Six
checks passed:

<!-- gate: output -->
```
check ok: exec by the builder identity is detected
check ok: the Secret read by the builder identity is detected
check ok: the cluster-admin binding is detected
check ok: the refused privileged Pod request is detected
check ok: Stratus dump-secrets is detected
check ok: Stratus create-admin-clusterrole is detected
```

The refused privileged Pod request alerts too, because the audit log records
requests the API server refused. One alert per action is a small sample, not
a rate: the lab ran six actions and counted six alerts. Then the lab deletes
the throwaway cluster (step 13) before the runtime tools start.

```bash
kind delete cluster --name p18-12-audit
```

<!-- gate: output -->
```
Deleting cluster "p18-12-audit" ...
Deleted nodes: ["p18-12-audit-control-plane"]
```

### Part 3: Falco, Falcosidekick, Talon and Tetragon

Step 14 applies the lab's namespaces, workloads and NetworkPolicies, 30
objects in all. Four namespaces enforce `restricted`: `p18-12-app`,
`p18-12-guarded`, `p18-12-naive` and `p18-12-response`. The two namespaces of
the agents, `p18-12-falco` and `p18-12-tetragon`, enforce `privileged`, and
each has an entry in `security/namespace-exceptions.yaml` that expires
2027-06-30. [Part 05
ch.09](../05-security/09-running-security-on-a-platform-team.md) covers how
the registry and its expiry work.

```bash
kubectl apply -f "<tmp>/p1812.uj7rfC/lab.yaml" 2>&1 | grep -c created
```

<!-- gate: output -->
```
30
```

```bash
kubectl get namespaces -l 'pod-security.kubernetes.io/enforce' --no-headers -o 'custom-columns=NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\.kubernetes\.io/enforce' | grep p18-12 | sort
```

<!-- gate: output -->
```
p18-12-app        restricted
p18-12-falco      privileged
p18-12-guarded    restricted
p18-12-naive      restricted
p18-12-response   restricted
p18-12-tetragon   privileged
```

```bash
kubectl wait --for=condition=Ready pod/web pod/nbclient -n p18-12-app --timeout=240s; kubectl wait --for=condition=Ready pod/victim -n p18-12-guarded --timeout=240s; kubectl wait --for=condition=Ready pod/legit -n p18-12-naive --timeout=240s; kubectl wait --for=condition=Ready pod/pager pod/pool -n p18-12-response --timeout=240s
```

<!-- gate: output -->
```
pod/web condition met
pod/nbclient condition met
pod/victim condition met
pod/legit condition met
pod/pager condition met
pod/pool condition met
```

The attacks in this chapter run in one Pod. It carries the baseline in full: a
numeric non-root user, a read-only root filesystem, no added capabilities, the
default seccomp profile and a memory limit, with `/tmp` as an `emptyDir`. Its
ServiceAccount is dedicated and mounts a token on purpose, because Part 4
reads that token. A default-deny ingress NetworkPolicy sits in the namespace.
The other lab Pods (`nbclient`, `victim`, `legit`, the pager and the pool)
have the same shape. `nbclient` runs a pinned `curl` image in the app
namespace, for the non-blocking connect of step 22b. They are in
`labs/18-12.sh`. Every image but that one is BusyBox 1.36 pinned by digest.
The excerpt below is the app namespace and the `web` Pod only. The script's
`lab.yaml` holds 30 objects, among them `nbclient`, `victim`, `legit`, the
pager, the pool, their Services and the NetworkPolicies of the response
namespace. Run the script, and do not hand-apply the excerpt, because the
later parts need the objects it leaves out.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-12-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: canary
  namespace: p18-12-app
data:
  canary-credentials: "canary_key = not-a-real-credential-0000\n"
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
  namespace: p18-12-app
automountServiceAccountToken: true # a dedicated identity; the atomic action reads its token
---
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: p18-12-app
  labels:
    app: web
spec:
  serviceAccountName: web
  automountServiceAccountToken: true
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    fsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
      command: ["sleep", "7200"]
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
          memory: 64Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: canary
          mountPath: /opt/canary
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: canary
      configMap:
        name: canary
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-12-app
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
```

Step 15 writes the runtime rules from scratch. The file uses no macro or list
from Falco's default ruleset, so it loads alone. The lists and macros are at
the top of [Writing a detection](#lists-macros-priority-and-tags). Here are
its seven rules, one of them a control. Each has the five required fields
([rule fields][falco-fields]) and a tag that names the ATT&CK technique. Read
them for three choices, and for the control rule that comes after them:

- Every rule is scoped by `p1812_in_app`, the hunt rule included, so a
  process in `kube-system` or on the node never matches. The scope is a list of
  namespaces, and a new application namespace has to be added to it.
- The canary rule has no allowlist, because nothing legitimate reads a decoy.
  The token rule has one, `p1812_token_readers`, which names the program
  `app-client`. An allowlist is an exception mechanism, and an exception is a
  place a rule goes quiet, so step 22a tests it: `app-client` reads the token
  and must stay silent, and an identical program with another name must alert.
- The cryptominer rule matches a process name or a command line. A renamed
  binary with no pool URL passes it. The pool-connection rule is a second
  line, on the port, and it had a gap. Its `p1812_outbound` macro first tested
  `evt.rawres>=0` only. Falco's default [`outbound` macro][macros] also accepts
  `evt.res = EINPROGRESS`, which a non-blocking connect returns, and it skips
  loopback and 0.0.0.0. Many real clients, and probably most miners, connect
  with non-blocking sockets, so the first version could miss them. It fired
  in the first recordings because BusyBox `nc` connects with a blocking
  socket. The macro now accepts `evt.res=EINPROGRESS` too, and step 22b
  replays a non-blocking connect against the fixed rule and against the first
  version, which is kept as a control.

<!-- gate: output -->
```
- rule: P1812 Shell spawned in app container
  desc: A shell started inside a container of an application namespace. Someone ran exec, or a process did.
  condition: p1812_exec and p1812_in_app and proc.name in (p1812_shells)
  output: >-
    P1812 Shell spawned in app container (cmd=%proc.cmdline user=%user.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name container=%container.name)
  priority: WARNING
  tags: [p18-12, container, mitre_execution, T1059.004]

- rule: P1812 Service account token read
  desc: A program that is not on the allowlist read the Pod's ServiceAccount token.
  condition: >
    p1812_open_read and p1812_in_app and fd.name contains "secrets/kubernetes.io/serviceaccount"
    and not proc.name in (p1812_token_readers)
  output: >-
    P1812 Service account token read (cmd=%proc.cmdline file=%fd.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: WARNING
  tags: [p18-12, container, mitre_credential_access, T1552.007]

- rule: P1812 Canary credentials read
  desc: Nothing legitimate reads the decoy credentials file, so any read is an intruder.
  condition: p1812_open_read and p1812_in_app and fd.name endswith "canary-credentials"
  output: >-
    P1812 Canary credentials read (cmd=%proc.cmdline file=%fd.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_credential_access, T1552.001]

- rule: P1812 Cryptominer process started
  desc: A process with a miner's name, or a command line that names a mining pool, started in a container.
  condition: >
    p1812_exec and p1812_in_app
    and (proc.name in (p1812_miner_names) or proc.cmdline contains "stratum+tcp://")
  output: >-
    P1812 Cryptominer process started (cmd=%proc.cmdline user=%user.name
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_impact, T1496.001]

- rule: P1812 Mining pool connection
  desc: A container connected to a port that mining pools use.
  condition: p1812_outbound and p1812_in_app and fd.sport in (p1812_pool_ports)
  output: >-
    P1812 Mining pool connection (cmd=%proc.cmdline dest=%fd.sip:%fd.sport
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: CRITICAL
  tags: [p18-12, container, mitre_impact, T1496.001]

# A control, kept so the lab can show what the first version of the macro missed.
# It is not a detection to keep: delete it once the fix is verified.
- rule: P1812 Mining pool connection, blocking connect only
  desc: The pool rule as first written, with a macro that misses a non-blocking connect.
  condition: p1812_outbound_blocking_only and p1812_in_app and fd.sport in (p1812_pool_ports)
  output: >-
    P1812 Mining pool connection, blocking connect only (cmd=%proc.cmdline dest=%fd.sip:%fd.sport
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: NOTICE
  tags: [p18-12, container, mitre_impact, T1496.001, control]

- rule: P1812 Process started in app container
  desc: Every process start in an application namespace. Useful for a hunt, far too noisy to keep.
  condition: p1812_exec and p1812_in_app
  output: >-
    P1812 Process started in app container (cmd=%proc.cmdline
    k8s.ns.name=%k8s.ns.name k8s.pod.name=%k8s.pod.name)
  priority: INFORMATIONAL
  tags: [p18-12, container, hunt]
```

The control rule is the pool rule as first written. It sits at NOTICE, which
is below the pager's Critical floor, so it never pages, and it has the tag
`control`. The pool rule's name is a prefix of the control's name, so a count
that searches the pager log for the pool rule must not match the control's
line. Step 28 anchors its search for that reason.

The shell rule maps to T1059.004 [ATT&CK][attack-shell]. That page lists Linux
and macOS, not containers, so the tag is the closest fit and not an exact one.
The last rule is at INFORMATIONAL. The Falco chart's `priority` is set to
`notice` below, so Falco never loads it, and Part 7 shows it dropped.

Step 16 checks the three chart archives against the digests their repositories
publish: Falco 9.2.2 (`b8a1aa98...`), Falco Talon 0.5.1 (`3caf5bf8...`) and
Tetragon 1.8.0 (`38a10bca...`). The indexes are at [Falco][falco-index] and
[Cilium][cilium-index].

<!-- gate: output -->
```
chart falco 9.2.2: index sha256 b8a1aa984c3d513ab1639be760e6a07a9eb203d4da77a45a1512d382b6d3687d
chart falco 9.2.2: file  sha256 b8a1aa984c3d513ab1639be760e6a07a9eb203d4da77a45a1512d382b6d3687d
chart falco 9.2.2: match
# ...
check ok: the Falco chart matches its published digest
check ok: the Falco Talon chart matches its published digest
check ok: the Tetragon chart matches its published digest
```

Step 17 installs Falco Talon 0.3.0 into `p18-12-response`. The chart's default
RBAC grants delete on namespaces, secrets, roles, clusterroles and configmaps
([chart values][talon-values]). The lab sets those to `null` and keeps only
what the install needs: reading Pods and workloads, writing NetworkPolicies
and Events, and holding a lease. It also carries the baseline in the chart's
own values. The Pod runs as a numeric non-root user with the default seccomp
profile, drops every capability, has a read-only root filesystem with an
`emptyDir` on `/tmp`, and has a memory limit. The excerpt below is the
transcript's `talon-values.yaml` with two stretches left out. The rules
override is at the end.

<!-- gate: output -->
```
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1234
  runAsGroup: 1234
  fsGroup: 1234
  seccompProfile:
    type: RuntimeDefault
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
resources:
  requests:
    cpu: 50m
    memory: 64Mi
  limits:
    memory: 256Mi
# ...
# The chart's default grants delete on namespaces, secrets and roles. This
# install needs to read Pods, write NetworkPolicies and Events, and hold a lease.
rbac:
  namespaces: null
  pods: ["get", "list"]
  podsEphemeralcontainers: null
  nodes: null
  podsLog: null
  podsExec: null
  podsEviction: null
  events: ["get", "update", "patch", "create"]
  daemonsets: ["get"]
  deployments: ["get"]
  replicasets: ["get"]
  statefulsets: ["get"]
  networkpolicies: ["get", "update", "patch", "create"]
  caliconetworkpolicies: null
  ciliumnetworkpolicies: null
  roles: null
  clusterroles: null
  configmaps: null
  secrets: null
  leases: ["get", "update", "patch", "watch", "create"]
config:
  rulesOverride: |
    - action: Cut egress
      description: Replace the Pod's egress with one rule that allows only loopback.
      actionner: kubernetes:networkpolicy
      parameters:
        allow_cidr:
          - "127.0.0.1/32"

    - rule: Isolate on a miner
      description: A miner process or a mining pool connection in the app namespace.
      match:
        rules:
          - P1812 Cryptominer process started
          - P1812 Mining pool connection
        output_fields:
          - k8s.ns.name=p18-12-app
      actions:
        - action: Cut egress

    - rule: Would isolate on a shell
      description: The same action on a noisy rule, in dry run, to see what it would have done.
      dry_run: "true"
      match:
        rules:
          - P1812 Shell spawned in app container
        output_fields:
          - k8s.ns.name=p18-12-app
      actions:
        - action: Cut egress

    - rule: Naive isolate on any shell
      description: Isolate on any shell. Only the false-positive drill uses it.
      match:
        rules:
          - P1812 Shell spawned in app container
        output_fields:
          - k8s.ns.name=p18-12-naive
      actions:
        - action: Cut egress
```

`Cut egress` is a `kubernetes:networkpolicy` action. It replaces the Pod's
egress with one NetworkPolicy that allows loopback. Its `allow_cidr` defaults
to `0.0.0.0/0`, which allows all IPv4 egress, so a rule with no parameters
cuts nothing for IPv4. The upstream sample writes `allow:` where the code reads
`allow_cidr`, so copying the sample sets nothing ([actionner
code][talon-code]). The policy is named after the Pod's owner and selects by
the owner's labels, and an owner with several replicas is isolated as a whole.
The three rules:

- `Isolate on a miner` cuts egress for the two miner rules in `p18-12-app`.
- `Would isolate on a shell` sets `dry_run` to `"true"`. Dry run is off by
  default ([rules][talon-rules]), so this rule logs what it would do and cuts
  nothing.
- `Naive isolate on any shell` acts on any shell in `p18-12-naive`. Only the
  false-positive drill in Part 6 uses it.

```bash
helm install falco-talon "<tmp>/p1812.uj7rfC/charts/falco-talon-0.5.1.tgz" --namespace p18-12-response -f "<tmp>/p1812.uj7rfC/talon-values.yaml" --post-renderer "<tmp>/p1812.uj7rfC/bin/talon-pin" 2>&1 | head -12
kubectl rollout status deployment/falco-talon -n p18-12-response --timeout=240s
kubectl get deployment falco-talon -n p18-12-response -o jsonpath='{.spec.template.spec.containers[0].image}'; echo
```

<!-- gate: output -->
```
NAME: falco-talon
LAST DEPLOYED: Sat Dec 12 04:04:22 2026
NAMESPACE: p18-12-response
STATUS: deployed
REVISION: 1
TEST SUITE: None
Waiting for deployment "falco-talon" rollout to finish: 0 of 1 updated replicas are available...
deployment "falco-talon" successfully rolled out
docker.io/falcosecurity/falco-talon:0.3.0@sha256:333224a111a0722ff3f418ffe6bc5d8a3be0941f37c67520bc845e62f1234ad3
```

Two chart problems needed a Helm post-renderer ([post-rendering][helm-pr]).
The chart copies `image.tag` into a label, and a tag with `@sha256` makes that
label longer than 63 bytes, which is why the first install failed. The chart
also renders `leader_election` as `default true`, so `leaderElection: false`
cannot turn it off, and with it on the log repeated `namespaces "falco" not
found` ([template][talon-template]). The lab's `bin/talon-pin` post-renderer
adds the digest and rewrites that line. The lab pins Helm v3.22.1. Helm 4
needs that post-renderer as a plugin, see
[07.01,
7e](../07-delivery/01-packaging-helm.md#7e-what-breaks-and-what-does-not).

Step 18 installs Falco 0.45.2 into `p18-12-falco`. The values use the modern
eBPF driver in its least-privileged mode, which asks for four capabilities
instead of a privileged container. The `tty` value is set so that Falco
flushes each alert at once. The values pin the images by digest, install the
default rules artifact `falco-rules:5.2.0` with falcoctl, turn off falcoctl's
follow mode, print JSON, set the `notice` floor and `rule_matching: all` (the
default is `first`, [falco.yaml][falco-yaml]). Falcosidekick has two outputs.
It sends `critical` alerts to a pager stand-in, through its `slack` output,
which posts to any webhook URL. It sends every alert to Talon ([Talon
docs][talon-sidekick]). The chart is in [falcosecurity/charts][falco-charts].

<!-- gate: output -->
```
tty: true
driver:
  kind: modern_ebpf
  modernEbpf:
    leastPrivileged: true
image:
  tag: "0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e"
falcoctl:
  image:
    tag: "0.14.3@sha256:2230fb4802aafe09455b58d38f8f1faedd8f09f042e9a18fffd397e63488c023"
  artifact:
    follow:
      enabled: false
  config:
    artifact:
      install:
        refs: [falco-rules:5.2.0]
falco:
  json_output: true
  priority: notice
  rule_matching: all
falcosidekick:
  enabled: true
  replicaCount: 1
  image:
    tag: "2.35.1@sha256:a9bb60d2c7742febd912315ca1155839abc0199bf322c58d3adbb8b0849fadb9"
  config:
    debug: true
    slack:
      webhookurl: "http://pager.p18-12-response.svc.cluster.local:8080/cgi-bin/page"
      minimumpriority: "critical"
    talon:
      address: "http://falco-talon.p18-12-response.svc.cluster.local:2803"
customRules:
```

Helm prints PodSecurity warnings for the Falco pods. They name an Unconfined
AppArmor annotation, the capabilities BPF, PERFMON, SYS_PTRACE and
SYS_RESOURCE, and hostPath volumes for the container engine sockets and
`/proc`. The Pod Security Standards forbid hostPath volumes at the baseline level, and
they allow only a short list of added capabilities, which does not include
BPF, PERFMON, SYS_PTRACE or SYS_RESOURCE ([Pod Security Standards][pss]), so
the namespace is `privileged`. The lab did not try a lower level, and it keeps
the namespace's audit and warn labels at `restricted`.

Those warnings also name two components that need none of that privilege and
still run without the baseline. The Falcosidekick Pod sets no
`allowPrivilegeEscalation: false`, no dropped capabilities, no `runAsNonRoot`
and no seccomp profile. The `falcoctl-artifact-install` init container sets no
`allowPrivilegeEscalation: false` and drops no capabilities. The Falco chart
has values for both (Falcosidekick's `podSecurityContext` and
`securityContext`, and the `falcoctl` container's `securityContext`), and the
lab did not set them. **The lab runs these two unhardened inside a privileged
namespace, so "only the agent needs privilege" is not what the run shows.**
In your cluster, set those values and re-run before you rely on the
namespace's boundary.

```bash
helm install falco "<tmp>/p1812.uj7rfC/charts/falco-9.2.2.tgz" --namespace p18-12-falco -f "<tmp>/p1812.uj7rfC/falco-values.yaml" 2>&1 | head -12
```

<!-- gate: output -->
```
NAME: falco
# ...
check ok: Falco and Falcosidekick are ready
```

```bash
kubectl get pods -n p18-12-falco -o wide --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
falco-falcosidekick-7bf75b96bf-tbwwt 1/1 Running
falco-q62hh 1/1 Running
```

```bash
kubectl logs -n p18-12-falco ds/falco -c falco 2>/dev/null | grep -iE 'Falco version|Loading rules|Loaded|engine|priority' | head -6 | cut -c1-180 | sed -E 's/@([0-9])/ \1/g'
```

<!-- gate: output -->
```
Sat Dec 12 04:04:44 2026: Falco version: 0.45.2 (x86_64)
Sat Dec 12 04:04:44 2026: Loaded plugin 'container 0.7.6' from file /usr/share/falco/plugins/libcontainer.so
Sat Dec 12 04:04:44 2026: [libs]: container: Enabled 'podman' container engine.
Sat Dec 12 04:04:44 2026: [libs]: container: Enabled 'docker' container engine.
Sat Dec 12 04:04:44 2026: [libs]: container: Enabled 'cri' container engine.
Sat Dec 12 04:04:44 2026: [libs]: container: Enabled 'containerd' container engine.
```

Step 19 installs Tetragon 1.8.0 from its own chart into `p18-12-tetragon`. The
values file pins the three images by digest and changes nothing else. The
script's first attempt uses the chart defaults, and it worked, so the
privileged fallback in the script never ran.

```bash
# attempt 1: the chart defaults, which keep the agent unprivileged and mount bpffs from an init container
helm install tetragon "<tmp>/p1812.uj7rfC/charts/tetragon-1.8.0.tgz" --namespace p18-12-tetragon -f "<tmp>/p1812.uj7rfC/tetragon-values.yaml" 2>&1 | head -12
```

Helm prints two PodSecurity warnings, one for the agent and one for the
operator, and the first matters. It says `restricted` would refuse the agent's
`hostNetwork`, the privileged init container that mounts bpffs, the Unconfined
AppArmor profile, the added capabilities and the hostPath volumes. The agent
adds DAC_OVERRIDE, SYSLOG, SYS_ADMIN, SYS_PTRACE and SYS_RESOURCE, as the
chart's values say ([Tetragon values][tetragon-values]).

<!-- gate: output -->
```
I1212 04:04:52.653192   29446 warnings.go:107] "Warning: would violate PodSecurity \"restricted:latest\": forbidden AppArmor profile (container \"tetragon\" must not set AppArmor profile type to \"Unconfined\"), host namespaces (hostNetwork=true), privileged (container \"mount-bpf-fs\" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (containers \"mount-bpf-fs\", \"export-stdout\" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers \"mount-bpf-fs\", \"export-stdout\" must set securityContext.capabilities.drop=[\"ALL\"]; container \"tetragon\" must not include \"DAC_OVERRIDE\", \"SYSLOG\", \"SYS_ADMIN\", \"SYS_PTRACE\", \"SYS_RESOURCE\" in securityContext.capabilities.add), restricted volume types (volumes \"cilium-run\", \"tetragon-run\", \"export-logs\", \"bpf-maps\", \"host-proc\" use restricted volume type \"hostPath\"), runAsNonRoot != true (pod or containers \"mount-bpf-fs\", \"export-stdout\", \"tetragon\" must set securityContext.runAsNonRoot=true), seccompProfile (pod or containers \"mount-bpf-fs\", \"export-stdout\", \"tetragon\" must set securityContext.seccompProfile.type to \"RuntimeDefault\" or \"Localhost\")"
I1212 04:04:52.657979   29446 warnings.go:107] "Warning: would violate PodSecurity \"restricted:latest\": seccompProfile (pod or container \"tetragon-operator\" must set securityContext.seccompProfile.type to \"RuntimeDefault\" or \"Localhost\")"
# ...
tetragon ready on 1 of 1 nodes (after 25 seconds)
```

The second warning is not for the agent. The `tetragon-operator` sets no
seccomp profile, and the operator needs no privilege. The chart's
`tetragonOperator.podSecurityContext` and
`tetragonOperator.containerSecurityContext` values set one ([Tetragon
values][tetragon-values]), and the lab did not use them, so the operator runs
unhardened too. The lab's values file pins images and sets nothing else, so
"changes nothing else" means no hardening was added anywhere.

The namespace is `privileged` for those reasons. The chart's values say
`hostNetwork` is required for process visibility. The Pod Security Standards
forbid host namespaces and hostPath volumes below `privileged`, and they
forbid a privileged init container and the capabilities BPF, PERFMON,
SYS_PTRACE, SYS_RESOURCE, SYS_ADMIN and SYSLOG ([Pod Security
Standards][pss]). DAC_OVERRIDE, which the agent also adds, is on the baseline's
allowed list, so it is not one of the reasons. The lab keeps the chart defaults and did not test a lower
level. The agent's power is the reason it gets its own namespace and a
registry entry, and why no workload shares it.

Run 2 set `tetragon.hostProcPath` to `/procHost`, as the Tetragon kind
quickstart does on Linux ([quickstart][tetragon-quickstart]). The agent stayed
in `ContainerCreating` with a FailedMount, because that path needs a kind
extraMount that the lab's cluster does not have. The chart default, `/proc`,
worked.

```bash
kubectl rollout status deployment/tetragon-operator -n p18-12-tetragon --timeout=120s
```

<!-- gate: output -->
```
deployment "tetragon-operator" successfully rolled out
```

```bash
kubectl get pods -n p18-12-tetragon --no-headers | awk '{print $1, $2, $3}'
kubectl get crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io --no-headers | awk '{print $1}'
```

<!-- gate: output -->
```
tetragon-bsbrk 2/2 Running
tetragon-operator-568c7df57b-s7t8t 1/1 Running
```

<!-- gate: output -->
```
tracingpolicies.cilium.io
tracingpoliciesnamespaced.cilium.io
```

```bash
kubectl logs -n p18-12-response deploy/falco-talon --tail=8 2>&1 | cut -c1-200
```

<!-- gate: output -->
```
2026-12-12T04:04:24Z INF init category=kubernetes status=success
2026-12-12T04:04:24Z INF init result="3 rule(s) has/have been successfully loaded"
2026-12-12T04:04:24Z INF init result="watch of rules enabled"
2026-12-12T04:04:24Z INF http result="Falco Talon is up and listening on 0.0.0.0:2803"
```

[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48928431492

[stratus-rel]: https://github.com/DataDog/stratus-red-team/releases/tag/v2.38.2

[stratus-gs]: https://stratus-red-team.cloud/user-guide/getting-started/

[stratus-kt]: https://stratus-red-team.cloud/attack-techniques/kubernetes/

[k8sa-rel]: https://github.com/falcosecurity/plugins/releases/tag/plugins%2Fk8saudit%2Fv0.18.0

[json-rel]: https://github.com/falcosecurity/plugins/releases/tag/plugins%2Fjson%2Fv0.7.4

[falco-fields]: https://falco.org/docs/concepts/rules/basic-elements/

[attack-shell]: https://attack.mitre.org/techniques/T1059/004/

[falco-index]: https://falcosecurity.github.io/charts/index.yaml

[cilium-index]: https://helm.cilium.io/index.yaml

[talon-values]: https://raw.githubusercontent.com/falcosecurity/charts/master/charts/falco-talon/values.yaml

[talon-code]: https://github.com/falcosecurity/falco-talon/blob/v0.3.0/actionners/kubernetes/networkpolicy/networkpolicy.go

[talon-rules]: https://falco-talon.github.io/docs/rules/

[helm-pr]: https://helm.sh/docs/topics/advanced/#post-rendering

[talon-template]: https://github.com/falcosecurity/charts/blob/master/charts/falco-talon/templates/secrets.yaml

[falco-yaml]: https://raw.githubusercontent.com/falcosecurity/falco/0.45.2/falco.yaml

[talon-sidekick]: https://falco-talon.github.io/docs/installation_usage/falcosidekick/

[tetragon-values]: https://github.com/cilium/tetragon/blob/v1.8.0/install/kubernetes/tetragon/values.yaml

[falco-charts]: https://github.com/falcosecurity/charts

[tetragon-quickstart]: https://tetragon.io/docs/getting-started/install-k8s/

### Part 4: one atomic action per technique

Part 4 runs the actions that the syscall rules are meant to catch. Each action
is one command, tagged with the ATT&CK technique it stands for, and each runs
in the `web` Pod of `p18-12-app`. Keep them small. If an alert does not fire
for a command, you want to know exactly which command it was.

Stratus Red Team has no technique for a shell in a Pod, a canary file, a pool
connection or a miner process, so every action here is a short command written
by hand ([Stratus Kubernetes techniques][stratus-kt]). The API-side rules are
checked against a real audit log in Part 2, and [Part 05 ch.08][p-05-08]
covers the audit rules.

**Step 20: the default rules are already noisy.** Before any action, the run's
Falco output already held alerts from the default ruleset. Count them by
priority and rule. The `<tmp>` in the path is the scratch directory the lab
wrote its Falco JSON to:

```bash
jq -r '[.priority, .rule] | @tsv' "<tmp>/p1812.uj7rfC/falco-all.jsonl" | sort | uniq -c | sort -nr | head -8
```

<!-- gate: output -->
```
     20 Notice  Redirect STDOUT/STDIN to Network Connection in Container
     14 Critical    Drop and execute new binary in container
      2 Notice  Contact K8S API Server From Container
```

The run printed `alerts before any action in an application namespace: 36`,
which is 20 + 14 + 2. The lab had done nothing yet. The lab did not trace any
of these alerts to a cause, so the chapter does not call them attacks or
noise. The point stands without a cause: a default ruleset that fires on a
quiet cluster needs an owner and a tuning pass before anything wakes a person.

**Step 21: five atomic actions, one per technique.** Each action is a `kubectl
exec` into the `web` Pod in `p18-12-app`. The line after the command is the
alert the lab's rule wrote for it. Every alert fired 0.08 seconds
after the command started.

**T1059.004, a shell in the container.** The ATT&CK page for Unix Shell lists
Linux, macOS, ESXi and network devices, not containers, so the mapping of a
container shell to this technique is the lab's own judgement
([T1059.004](https://attack.mitre.org/techniques/T1059/004/)). The command
prints the UID the shell runs as:

```bash
# T1059.004: a shell in the container
kubectl exec -n p18-12-app web -- sh -c 'id -u'
```

<!-- gate: output -->
```
10001
```

<!-- gate: output -->
```
-> P1812 Shell spawned in app container fired for web, 0.08 s after the command started
```

<!-- gate: output -->
```
check ok: no automatic isolation after the shell alone (the Talon rule is in dry run)
```

A shell alone should not isolate a Pod. The lab's response rule was in dry
run, so the check confirms that nothing was cut at this point.

**T1552.007, read the ServiceAccount token.** The token is a credential the
Pod reads through the API. The command prints only its length. The token
itself is never printed to the terminal or to this page
([T1552.007](https://attack.mitre.org/techniques/T1552/007/)):

```bash
# T1552.007: read the ServiceAccount token (the length is printed, not the token)
kubectl exec -n p18-12-app web -- cat /var/run/secrets/kubernetes.io/serviceaccount/token | wc -c
```

<!-- gate: output -->
```
1162
```

<!-- gate: output -->
```
-> P1812 Service account token read fired for web, 0.08 s after the command started
```

**T1552.001, read a decoy credentials file.** The file is a canary. Its
content is a fake string, so a read exposes nothing real. Any read of it is an
alert by design ([T1552.001](https://attack.mitre.org/techniques/T1552/001/)):

```bash
# T1552.001: read the decoy credentials file
kubectl exec -n p18-12-app web -- cat /opt/canary/canary-credentials
```

<!-- gate: output -->
```
canary_key = not-a-real-credential-0000
```

<!-- gate: output -->
```
-> P1812 Canary credentials read fired for web, 0.08 s after the command started
```

**T1496.001, a connection to a mining pool.** The command sends a line to the
pool Service on port 3333. The Service is in the response namespace and stands
in for a pool. Nothing is mined here
([T1496.001](https://attack.mitre.org/techniques/T1496/001/)):

```bash
# T1496.001: connect to a mining pool port
kubectl exec -n p18-12-app web -- sh -c 'echo hello | nc -w 2 pool.p18-12-response.svc.cluster.local 3333'; echo exit=$?
```

<!-- gate: output -->
```
exit=0
```

<!-- gate: output -->
```
-> P1812 Mining pool connection fired for web, 0.08 s after the command started
```

The pool connection also made Talon cut the Pod's egress. That is the lab's
step 22, and Part 6 shows it. In the transcript the fifth action runs after
that step, once the lab has deleted the NetworkPolicy so that the second
isolation starts from a clean Pod. It is shown here with the other four.

**T1496.001 again, a process named like a miner.** The fifth action copies
BusyBox to a file called `xmrig` and runs it. The miner never starts, because
BusyBox has no `xmrig` applet. The alert is for the process start, not for any
mining, and that is the only thing this action can prove
([T1496.001](https://attack.mitre.org/techniques/T1496/001/)):

```bash
# T1496.001: run a process named like a miner (a copy of busybox called xmrig)
kubectl exec -n p18-12-app web -- sh -c 'cp /bin/busybox /tmp/xmrig && /tmp/xmrig --url stratum+tcp://pool.example.invalid:3333'; echo exit=$?
```

<!-- gate: output -->
```
xmrig: applet not found
command terminated with exit code 127
exit=127
```

<!-- gate: output -->
```
-> P1812 Cryptominer process started fired for web, 0.08 s after the command started
```

**Step 22a: a negative test for every syscall rule.** A rule that fires on its
attack has passed half a test. The other half is that it stays silent on what
looks like the attack and is not. These steps run after step 22 in the
transcript. Each test below is aimed at one rule, and each must stay silent:
a command that is not a shell, an ordinary file read and a directory listing,
a shell in `p18-12-response`, which no rule watches, a connection to the
pager's port 8080, which is not a pool port, and a command line that mentions
`xmrig` and starts no miner.

The token rule has an allowlist, so it gets two tests that differ in one
thing. The lab writes two identical scripts into `web`, `app-client` and
`app-other`. Each reads the token. Only `app-client` is on
`p1812_token_readers`:

```bash
kubectl exec -n p18-12-app web -- sh -c 'printf "#!/bin/sh\nread -r t < /var/run/secrets/kubernetes.io/serviceaccount/token\necho \"read \${#t} characters\"\n" > /tmp/app-client; cp /tmp/app-client /tmp/app-other; chmod 755 /tmp/app-client /tmp/app-other; /tmp/app-client; /tmp/app-other'
```

<!-- gate: output -->
```
read 1162 characters
read 1162 characters
```

A silent result is also what a broken pipeline prints, so the lab ends with
controls. Falco judges events in order, so once a real canary read alerts, the
events before it have been judged. The control runs once in `web` and once in
`nbclient`, and each negative is counted only between its own start and the
control that follows it. The pager's namespace has no rule, so no control can
run there. The shell-in-the-pager negative leans on the order of events in
the two controls after it.

<!-- gate: output -->
```
control: the canary rule fired 0.08 s after the read in web
# ...
control: the canary rule fired 0.11 s after the read in nbclient
```

<!-- gate: output -->
```
silent: the token read by app-client, which is on the allowlist (0 alerts)
fired:  the token read by app-other, which is not on the allowlist (1 alerts, expected)
silent: the shell rule, for commands in web that are not a shell (0 alerts)
silent: the shell rule, for a shell in p18-12-response (0 alerts)
silent: the canary rule, for an ordinary file read and a directory listing (0 alerts)
silent: the pool rule, for a connection to port 8080 (0 alerts)
silent: the miner rule, for a command line that only mentions one (0 alerts)
```

The allowlisted reader stayed silent and its twin alerted once. Every other
test stayed silent. One caveat on the canary line: the rule needs an open for
reading of a regular file whose name ends in `canary-credentials`, and `ls`
only reads the directory, so the listing could never match. Only the read of
`/etc/hostname` is a real negative for that rule, and the listing adds
nothing to it. All eight checks passed, among them one that the controls
were detected:

<!-- gate: output -->
```
check ok: the control reads were detected, so the silent results are not a late alert
check ok: the allowlisted reader app-client does not fire the token rule
check ok: a reader off the allowlist, app-other, fires the token rule
check ok: a command that is not a shell does not fire the shell rule
check ok: a shell outside the application namespaces does not fire the shell rule
check ok: an ordinary file read does not fire the canary rule
check ok: a connection to a non-pool port does not fire the pool rule
check ok: a command line that only mentions a miner does not fire the miner rule
```

Each result is one run of one input. A rule can still alert on a variant that
none of these tried, and the allowlist matches the process name, so a
program that takes the name `app-client` also passes. The test shows the
allowlist works as written, not that it is safe.

**Step 22b: a non-blocking connect.** BusyBox `nc` and `wget` connect with a
blocking socket. `curl` uses a non-blocking one, so its `connect` returns
`EINPROGRESS` while the handshake finishes. The step runs `curl` from the
`nbclient` Pod, against the pool rule as fixed and against the control rule,
the pool rule as first written:

```bash
kubectl exec -n p18-12-app nbclient -- sh -c 'curl -s -m 3 telnet://pool.p18-12-response.svc.cluster.local:3333 </dev/null; echo exit=$?'
```

<!-- gate: output -->
```
exit=0

-> P1812 Mining pool connection fired for nbclient, 0.08 s after the command started

the pool rule as fixed, curl (non-blocking): DETECTED
the pool rule as first written, curl (non-blocking): MISSED
the pool rule as first written, nc (blocking): DETECTED
check ok: Falco Talon cut the egress of the Pod that made the non-blocking connect
```

The fixed rule saw the connect and the first version missed it, which is the
gap the macro comment describes. The first version still sees a blocking
`nc`, so the control is not broken. This is one client on one run, and it
shows that `EINPROGRESS` is the difference, not that every miner is covered.
The `nbclient` Pod also got a Talon NetworkPolicy, and the lab deletes it
after the check.

**Step 23: the detection coverage matrix.** The matrix has one row for each
technique and source. The five `syscall` rows are DETECTED, each with the
seconds from the command start to the alert. The six `k8s_audit` rows are
DETECTED too, from the replay of the real audit log in step 12, and they have
no latency, because the replay reads a finished log. Two more rows are for the
non-blocking connect of step 22b, with the rule as fixed and as first
written.

<!-- gate: output -->
```
technique  source    rule                                       result    seconds
T1609      k8s_audit P1812 Exec into pod by a workload identity DETECTED  -
T1552.007  k8s_audit P1812 Secret read by an unlisted workload identity DETECTED  -
T1552.007  k8s_audit P1812 Secrets listed across all namespaces (Stratus) DETECTED  -
T1098.006  k8s_audit P1812 RBAC grants cluster-admin (kubectl)  DETECTED  -
T1098.006  k8s_audit P1812 RBAC grants a wildcard (Stratus)     DETECTED  -
T1610      k8s_audit P1812 Privileged pod requested (refused)   DETECTED  -
T1059.004  syscall   P1812 Shell spawned in app container       DETECTED  0.08
check ok: P1812 Shell spawned in app container detects its atomic action
T1552.007  syscall   P1812 Service account token read           DETECTED  0.08
check ok: P1812 Service account token read detects its atomic action
T1552.001  syscall   P1812 Canary credentials read              DETECTED  0.08
check ok: P1812 Canary credentials read detects its atomic action
T1496.001  syscall   P1812 Mining pool connection               DETECTED  0.08
check ok: P1812 Mining pool connection detects its atomic action
T1496.001  syscall   P1812 Cryptominer process started          DETECTED  0.08
check ok: P1812 Cryptominer process started detects its atomic action
# a non-blocking connect (curl), against the rule as fixed and as first written
T1496.001  syscall   P1812 Mining pool connection (curl)        DETECTED  0.08
T1496.001  syscall   P1812 Mining pool connection, blocking connect only (curl) MISSED    -
check ok: the fixed pool rule detects a non-blocking connect
check ok: the pool rule as first written misses the non-blocking connect
check ok: the pool rule as first written still sees the blocking connect
```

A matrix lists what was tested, not what is safe. A DETECTED row says that one
action fired one rule in one run. It says nothing about the variants of that
technique the lab did not run. The MISSED row is the useful one: it is the
first version of the pool rule, kept as a control, and it shows the gap that
the fixed macro closes. A MISSED row means one of three things, a rule that
failed, a test that did not run, or a test that was wrong, and you find out
which before you act.

### Part 5: Tetragon Sigkill against Falco

Falco tells you what happened. Tetragon can act on it in the kernel. This part
puts a Sigkill policy on the same canary read, in one namespace, and compares
the result with the Falco alert for the same read.

**Step 24: the host kernel decides what Tetragon can enforce.** The Sigkill
action needs support for large BPF programs, normally kernel 5.3 or later, and
the Override action needs a kernel compiled with `CONFIG_BPF_KPROBE_OVERRIDE`
([Tetragon selectors][tg-selectors]). Check the host before you write a
policy. The lab reads the kernel release, three config options and the active
LSM list. Only the first option is tied to an action in this chapter. The
script's header lists a kernel with BTF as a need of its host, and the lab
does not use the BPF LSM:

```bash
uname -r
grep -E '^CONFIG_(BPF_KPROBE_OVERRIDE|BPF_LSM|DEBUG_INFO_BTF)=' "/boot/config-$(uname -r)" 2>&1 | head -5
cat /sys/kernel/security/lsm 2>&1; echo
```

<!-- gate: output -->
```
7.0.0-1018-aws
CONFIG_BPF_LSM=y
CONFIG_DEBUG_INFO_BTF=y
CONFIG_BPF_KPROBE_OVERRIDE=y
lockdown,capability,landlock,yama,apparmor,bpf,ima,evm
```

All three options are set on this host, and the LSM list includes `bpf`. The
kernel is 7.0, well past 5.3. An option being set is not the same as the
action working, and the lab did not run Override.

**Step 25: the policy, applied to one namespace.** The policy is a
`TracingPolicyNamespaced`, so it applies only to Pods in its own namespace
([Tetragon namespaced policies][tg-filter]). It hooks the kernel function
`security_file_permission`. Its selector matches a file whose path ends in
`canary-credentials` and whose access is `MAY_READ` (the value 4), and its
action is `Sigkill`. The hook and the `MAY_READ` match follow Tetragon's
upstream [file monitoring enforcement example][tg-example].

Save the manifest as a file and apply it. The lab wrote its copy to the
scratch directory `<tmp>`, and the command below is the one it ran:

```yaml
apiVersion: cilium.io/v1alpha1
kind: TracingPolicyNamespaced
metadata:
  name: p18-12-canary-kill
  namespace: p18-12-guarded
spec:
  kprobes:
    - call: "security_file_permission"
      syscall: false
      return: true
      args:
        - index: 0
          type: "file"
        - index: 1
          type: "int"
      returnArg:
        index: 0
        type: "int"
      selectors:
        - matchArgs:
            - index: 0
              operator: "Postfix"
              values:
                - "canary-credentials"
            - index: 1
              operator: "Equal"
              values:
                - "4" # MAY_READ
          matchActions:
            - action: Sigkill
```

```bash
kubectl apply -f "<tmp>/p1812.uj7rfC/tracing-policy.yaml"
```

<!-- gate: output -->
```
tracingpolicynamespaced.cilium.io/p18-12-canary-kill created
```

Then ask the Tetragon agent which policies it has loaded:

```bash
kubectl exec -n p18-12-tetragon ds/tetragon -c tetragon -- tetra tracingpolicy list 2>&1 | cut -c1-160
```

<!-- gate: output -->
```
ID   NAME                 DOMAIN   STATE     FILTERID   NAMESPACE        SENSORS          KERNELMEMORY   MODE      NPOST   NENFORCE   NMONITOR
2    p18-12-canary-kill   k8s      loading   2          p18-12-guarded   generic_kprobe   0 B            unknown   0       0          0
```

The list shows the policy in `p18-12-guarded`. Its state reads `loading` in
this capture, so the list alone does not prove enforcement. The kill in step
26 is the evidence for that.

The first run applied the policy while the Tetragon agent was not ready. The
check that follows the apply therefore retries the list instead of running
once. If you see the policy missing on a first apply, wait for the agent and
list again before you read anything into it.

**Step 26: the same read, in a watched namespace and in the guarded one.**
Three reads run: the canary read in the watched namespace, the same read in
the guarded namespace, and a read in the guarded namespace that the policy
does not match. The watched read completes, the guarded read is killed, and
the unmatched read completes.

```bash
kubectl exec -n p18-12-app web -- cat /opt/canary/canary-credentials; echo exit=$?
```

<!-- gate: output -->
```
canary_key = not-a-real-credential-0000
exit=0
```

```bash
kubectl exec -n p18-12-guarded victim -- cat /opt/canary/canary-credentials; echo exit=$?
```

<!-- gate: output -->
```
command terminated with exit code 137
exit=137
```

```bash
# a read the policy does not match, in the guarded namespace
kubectl exec -n p18-12-guarded victim -- cat /etc/hostname >/dev/null; echo exit=$?
```

<!-- gate: output -->
```
exit=0
```

<!-- gate: output -->
```
check ok: the guarded read is killed (exit 137)
check ok: the watched read completes (exit 0)
```

The exit code 137 is what the blocked read returns. The [Tetragon enforcement
guide][tg-enforce-gs] shows the same code for a blocked read. The canary text
was not printed in the guarded namespace, and the unmatched read of
`/etc/hostname` was not affected. The same file read in `p18-12-app`, which
has no policy, completed. So the policy is narrow in this run: the namespace,
the file suffix and the access bit all have to match. The lab did not vary
them one at a time, so the run shows the narrowness only for these three
reads.

Next, Tetragon's own record of the kill. The export lists each kprobe event
with its policy, action, function, namespace, Pod and binary:

```bash
# Tetragon recorded the kill; Falco recorded the read in both namespaces
kubectl logs -n p18-12-tetragon ds/tetragon -c export-stdout --tail=3000 | jq -c 'select(.process_kprobe != null) | .process_kprobe | {policy: .policy_name, action, function: .function_name, ns: .process.pod.namespace, pod: .process.pod.name, binary: .process.binary}' | sort | uniq -c
```

<!-- gate: output -->
```
      2 {"policy":"p18-12-canary-kill","action":"KPROBE_ACTION_SIGKILL","function":"security_file_permission","ns":"p18-12-guarded","pod":"victim","binary":"/bin/cat"}
```

<!-- gate: output -->
```
check ok: Tetragon recorded the Sigkill
```

And Falco's record of the same canary rule, by namespace, Pod and priority:

```bash
jq -r 'select(.rule == "P1812 Canary credentials read") | [.output_fields["k8s.ns.name"], .output_fields["k8s.pod.name"], .priority] | @tsv' "<tmp>/p1812.uj7rfC/falco-all.jsonl" | sort | uniq -c
```

<!-- gate: output -->
```
      4 p18-12-app  web Critical
      2 p18-12-guarded  victim  Critical
```

<!-- gate: output -->
```
check ok: Falco alerted on the guarded read as well
```

Falco alerted on the read in both namespaces: three times in the app namespace
and twice in the guarded one. The counts match the commands. The guarded read
ran twice, once to print and once for the check that reads its exit code, and
the Tetragon export shows both kills. The app read ran three times: in step
21, in step 26 and in the check. Falco records the read in both places, and
Tetragon stops it in the guarded namespace only. The two are complementary,
and neither one replaces the other.

Be exact about what Sigkill does. The Tetragon docs say that sending a SIGKILL
"does not always stop the operation being performed by the process that
triggered the operation", and give a `write()` as the example. It does ensure
that the process is terminated synchronously ([Tetragon
enforcement][tg-enforce]). The exit code and the kill event show that the
`cat` process died. They do not show whether the kernel had already let the
read through. Stopping the operation itself takes the Override action, which
the host's kernel supports but the lab did not run. Override is under [Cited,
not run](#cited-not-run).

Two limits follow. A Sigkill policy kills whoever makes the matching call, so
a wrong match kills a legitimate process, and a guarded namespace is the safe
place to try one. And Tetragon's kill record says that a process died, while
Falco's alert is the record of what it tried to read, so a kill needs the
alert behind it to explain the stop to whoever is paged.

### Part 6: automatic isolation, and what it costs when the alert is wrong

Talon does not wait for a person. When a rule matches, it runs an action. In
this lab the action is `kubernetes:networkpolicy`, which writes a
NetworkPolicy that cuts a Pod's egress. In this run the policy was the only
change, so deleting that policy puts the Pod back.

**Step 22: Talon cuts the egress after the pool connection.** After the pool
connection of Part 4, the transcript's first check is that Talon created a
NetworkPolicy for the Pod. The policy is named after the Pod's owner, which
for a bare Pod is the Pod, selects it by its labels, and is typed `Egress`.
Its one egress rule allows one destination, `127.0.0.1/32`:

```bash
kubectl get networkpolicy web -n p18-12-app -o json | jq '{name: .metadata.name, managedBy: .metadata.labels["app.kubernetes.io/managed-by"], podSelector: .spec.podSelector, policyTypes: .spec.policyTypes, egress: .spec.egress}'
```

<!-- gate: output -->
```
{
  "name": "web",
  "managedBy": null,
  "podSelector": {
    "matchLabels": {
      "app": "web"
    }
  },
  "policyTypes": [
    "Egress"
  ],
  "egress": [
    {
      "to": [
        {
          "ipBlock": {
            "cidr": "127.0.0.1/32"
          }
        }
      ]
    }
  ]
}
```

Nothing else is allowed, so the Pod cannot resolve the pool's name either. The
lookup needs egress to a DNS server, and that egress is gone. The cut is not
precise. It removes DNS and everything else the Pod sends. The same command
that succeeded in Part 4 now fails:

```bash
kubectl exec -n p18-12-app web -- sh -c 'echo hello | nc -w 2 pool.p18-12-response.svc.cluster.local 3333'; echo exit=$?
```

<!-- gate: output -->
```
nc: bad address 'pool.p18-12-response.svc.cluster.local'
command terminated with exit code 1
exit=1
```

The `bad address` message is a name-lookup failure. The Pod never got an
address to try. The rule that fired is in Talon's own log, as the notifier
line's `rule="Isolate on a miner"` shows (the transcript cuts each log line at
260 columns):

```bash
kubectl logs -n p18-12-response deploy/falco-talon --tail=40 | grep -iE 'networkpolicy|Isolate|Would|dry' | tail -6 | cut -c1-260
```

<!-- gate: output -->
```
# ...
2026-12-12T04:05:49Z INF notification action="Cut egress" actionner=kubernetes:networkpolicy notifier=k8sevents rule="Isolate on a miner" stage=action status=success trace_id=
```

Deleting the policy restores the Pod. The transcript does that before the next
attack step, so that the second isolation starts from a clean Pod:

```bash
# the policy is the only change, so deleting it restores the Pod
kubectl delete networkpolicy web -n p18-12-app
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "web" deleted from p18-12-app namespace
```

The second isolation came from the miner-named process, the fifth action of
Part 4 ([T1496.001](https://attack.mitre.org/techniques/T1496/001/)). The
"Cryptominer process started" rule fired 0.08 s after the command, and the
transcript checks that Talon cut the egress again. The step closes by deleting
that policy:

<!-- gate: output -->
```
check ok: Falco Talon cut the Pod's egress again after the miner process
```

```bash
kubectl delete networkpolicy web -n p18-12-app --ignore-not-found
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "web" deleted from p18-12-app namespace
```

**Why `allow_cidr` matters.** The one setting that decides what stays
reachable is `allow_cidr` on the `kubernetes:networkpolicy` action. Its
default is `0.0.0.0/0`, which allows all IPv4 egress. A rule that leaves
`allow_cidr` unset therefore cuts nothing. The lab's policy allows only
`127.0.0.1/32`, so the cut is total, except that traffic to and from the node
where a Pod runs is always allowed under NetworkPolicy ([Kubernetes
docs][k8s-netpol]). The upstream sample `rules.yaml` at v0.3.0 writes `allow:`
where the code reads `allow_cidr`, so copying the sample does not set the
value you think it sets. Check the [actionner list][actionners] and the
[v0.3.0 sample][rules] before you trust a rule.

**Dry run.** The shell rule in the app namespace, `Would isolate on a shell`,
is set to `dry_run`. After the first shell action the transcript checks that
no automatic isolation followed (Part 4). The Talon log also shows `P1812
Shell spawned in app container` events matching, but the transcript cuts its
lines before any field that would mark them as dry run, so the check that
nothing was isolated is the evidence. The `dry_run` field defaults to false,
so a rule runs live unless it is set. The field is in the [Talon rule
reference][talon-rules].

#### A deliberate false positive (step 27)

The namespace `p18-12-naive` has a Talon rule that isolates on any shell. This
step breaks a legitimate Pod on purpose, so that the cost of the rule is
visible. Nothing in this step is an attack.

The Pod starts healthy. Its check to the pager Service exits 0:

```bash
kubectl exec -n p18-12-naive legit -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/; echo exit=$?
```

<!-- gate: output -->
```
exit=0
```

Next, a person runs one maintenance command through a shell. It is a true
shell alert, and no attack is involved:

```bash
# a person runs one maintenance command through a shell: a true shell alert, and no attack
kubectl exec -n p18-12-naive legit -- sh -c 'echo maintenance'
```

<!-- gate: output -->
```
maintenance
```

<!-- gate: output -->
```
check ok: Talon isolated the legitimate Pod on a harmless shell (the false positive)
```

The same check now fails. Talon has cut the Pod's egress:

```bash
kubectl exec -n p18-12-naive legit -- wget -q -T 3 -O /dev/null http://pager.p18-12-response.svc.cluster.local:8080/; echo exit=$?
```

<!-- gate: output -->
```
wget: bad address 'pager.p18-12-response.svc.cluster.local:8080'
command terminated with exit code 1
exit=1
```

<!-- gate: output -->
```
check ok: the legitimate Pod lost its egress
from the command to the outage: about 40.38 s including the checks
```

The 40.38 s is the script's wall clock from the maintenance command to the
verified outage. The script polls once a second for the alert and for the
policy, then retries the lookup, so the figure is a ceiling on how long the
outage took to appear. It does not measure Talon's speed. What it shows is the
cost: a harmless command took a Pod's network away, and nothing in the rule
could tell the difference. The policy Talon wrote has the same shape as the
one above:

```bash
kubectl get networkpolicy legit -n p18-12-naive -o json | jq '{name: .metadata.name, podSelector: .spec.podSelector, egress: .spec.egress}'
```

<!-- gate: output -->
```
{
  "name": "legit",
  "podSelector": {
    "matchLabels": {
      "app": "legit"
    }
  },
  "egress": [
    {
      "to": [
        {
          "ipBlock": {
            "cidr": "127.0.0.1/32"
          }
        }
      ]
    }
  ]
}
```

Delete the policy to restore the Pod:

```bash
kubectl delete networkpolicy legit -n p18-12-naive
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "legit" deleted from p18-12-naive namespace
```

<!-- gate: output -->
```
check ok: deleting the policy restores the legitimate Pod
```

The lesson is about the rule, not the Pod. Automatic action needs a rule with
a low false-positive rate and a dry-run period before it is allowed to act. A
shell alone is a weak signal, because a person can open a shell in a container
for an ordinary reason, and the rule cannot tell that reason apart. The
[network policy chapter](../02-networking/06-network-policies.md) covers
NetworkPolicy itself and the requirement that the network plugin enforces it.

### Part 7: the security alert map

Step 28 reads the run's alerts and sorts the lab's own rules into three
routes: page a person, log for a hunt, or drop. Falcosidekick's `slack` output
has a `minimumpriority` of `critical`, and its alerts reach the pager
stand-in, a Pod that appends each page to a file. The table is the script's
own output. A rule counts as paged when its name appears in that file.

<!-- gate: output -->
```
pages received by the pager stand-in: 25
priority    rule                                     in Falco   paged    route
CRITICAL    P1812 Cryptominer process started        2          2        page
CRITICAL    P1812 Mining pool connection             2          2        page
CRITICAL    P1812 Canary credentials read            7          7        page
WARNING     P1812 Shell spawned in app container     9          0        log
WARNING     P1812 Service account token read         2          0        log
INFO        P1812 Process started in app container   0          0        dropped
```

Read the table row by row:

- The three CRITICAL rules paged, and each page matches an alert in Falco (2
  of 2, 2 of 2, 7 of 7).
- The two WARNING rules are logged and never paged. They are real signals, but
  weak on their own, and a hunter wants them next to other events.
- The INFORMATIONAL rule fired 0 times and paged 0 times. It never ran,
  because Falco's `priority` floor is `notice`, so the chart's Falco does not
  load it. That is the drop, and it happens before any alert exists.

To tie the routes to the severity matrix in [15.10][p-15-10], treat this as a
starting map, not something the lab ran. A page opens triage, and a Critical
runtime alert in an application namespace starts at P1 (tenant isolation
suspected), which the on-call raises or lowers. The log route fits P3, with no
page, until a hunt joins it to other events. A dropped rule has no severity,
because it raises no alert.

The rule the table applies is short: **page what a person must act on now, log
what a hunt needs, drop the rest.** A route that follows priority is only as
good as the priority labels.

The pager received 25 pages, and the table accounts for 11 of them. The step
then counts the alerts that did not come from the lab's rules. The command
reads the run's Falco output file in the script's scratch directory, so run it
against your own output:

```bash
jq -r 'select(.rule | startswith("P1812") | not) | [.priority, .rule] | @tsv' "<tmp>/p1812.uj7rfC/falco-all.jsonl" | sort | uniq -c | sort -nr | head -6
```

<!-- gate: output -->
```
     28 Notice  Redirect STDOUT/STDIN to Network Connection in Container
     14 Critical    Drop and execute new binary in container
      2 Notice  Contact K8S API Server From Container
```

That is 44 alerts from the default ruleset (28 + 14 + 2), and 14 of them are
Critical. The lab's own rules fired 23 times: 22 in the table's "in Falco"
column, and one from the control rule, which the table leaves out. So the file
holds 67 alerts, which is what the step's last line reports. The numbers also
fit together another way: 25 pages is 11 pages from the lab's Critical rules
plus 14, the count of Critical alerts from the default ruleset,
and the sidekick floor is `critical`. The transcript does not show a page for
a default rule, so that is a reading of the arithmetic and not a record. Check
it in your own run before you rely on it: count the lines of the pager's file
that name a default rule. If it holds, the default ruleset's Critical alerts
page too, and the route needs a review before anyone is woken by it. The
script's own comment says nothing here pages on the default ruleset, and the
count of pages does not support that comment.

The count of default alerts also grew during the run: 36 before any action
(Part 4, step 20) and 44 here, all 8 of the extra alerts being `Redirect
STDOUT/STDIN to Network Connection in Container`. The transcript does not say
why.

### Part 8: the game day

This game day runs steps 28a, 29 and 30. A responder follows the runbook in
[05.08][p-05-08] and works the drill from the alert to a recovered Pod. The
responder is a script, so read the timings below with that in mind. Before the
attack the script deletes every NetworkPolicy in `p18-12-app`, with output
hidden, so that Talon's policy is the only one the drill sees. The final apply
of `lab.yaml` puts the others back.

**Step 28a: the quarantine policy on its own.** The drill below runs after
Talon has cut the same Pod's egress, so its check cannot tell the two policies
apart. Step 28a runs first, with Talon's policy gone: the script deletes every
policy in `p18-12-app`, so the quarantine policy is the only one. The egress
probe goes to the pager on port 8080, which no Talon rule matches, so the probe
cannot make Talon cut the Pod again. The probe uses the Service's address, so
a failure is the connection and not the name lookup. A second probe checks
ingress: a listener in `web`, and a connection to it from `legit` in another
namespace. The quarantine policy is the YAML shown in the drill below, and
the Pod meets it in four states: no policy, the policy without the label, the
label, and the label removed.

<!-- gate: output -->
```
no policy: egress to the pager exit=0; a connection into web from another namespace exit=0
```

<!-- gate: output -->
```
policy applied, Pod not labelled: egress exit=0
```

<!-- gate: output -->
```
Pod labelled: egress exit=1; a connection into web from another namespace exit=1
```

<!-- gate: output -->
```
p18-12-quarantine
```

<!-- gate: output -->
```
label removed: egress exit=0; a connection into web from another namespace exit=0
```

The policy did nothing until the Pod carried the label. With the label, both
directions failed, and with the label removed both worked again. The listing
shows the quarantine policy as the only policy in the namespace, so Talon did
not add one. Seven checks passed:

<!-- gate: output -->
```
check ok: no policy is left in the namespace before the first probe
check ok: with no policy on it, web reaches the pager and accepts a connection
check ok: the quarantine policy changes nothing until the Pod carries the label
check ok: the label alone cuts web's egress, with no other policy on the Pod
check ok: the label alone cuts web's ingress, with no other policy on the Pod
check ok: Talon did not add a policy of its own: the quarantine policy is the only one
check ok: removing the label restores both directions
```

The probe's exit status of 1 is `nc`'s own, and a timeout would also exit
non-zero, so the checks read "not zero" for the cut. Each probe is one
connection, and the test did not check a port other than 8080 or a Pod in
the same namespace. The script deleted `default-deny-ingress` along with the
rest, and the final apply of `lab.yaml` in the drill puts it back.

The attack has three parts: discovery, a token read, and a miner. The first is
a user ID check and a look at the canary directory:

```bash
kubectl exec -n p18-12-app web -- sh -c 'id -u; ls /opt/canary > /dev/null'
```

<!-- gate: output -->
```
10001
```

Next the token is read from the Pod's mounted ServiceAccount path. The count
of bytes is the only output:

```bash
kubectl exec -n p18-12-app web -- cat /var/run/secrets/kubernetes.io/serviceaccount/token | wc -c
```

<!-- gate: output -->
```
1162
```

Then the miner, with the same busybox copy and the same `xmrig` name as Part
4:

```bash
kubectl exec -n p18-12-app web -- sh -c 'cp /bin/busybox /tmp/xmrig && /tmp/xmrig --url stratum+tcp://pool.example.invalid:3333'; echo exit=$?
```

<!-- gate: output -->
```
xmrig: applet not found
command terminated with exit code 127
exit=127
```

The pager stand-in received the page, and the transcript prints its epoch
clock for that moment.

**Responder steps.** The responder acknowledges and then isolates. First the
responder lists the policies in the namespace, which shows the one Talon wrote
and nothing else:

```bash
kubectl get networkpolicy -n p18-12-app --no-headers | awk '{print $1}'
```

<!-- gate: output -->
```
web
```

The responder then applies a quarantine NetworkPolicy and labels the Pod. The
policy selects any Pod labelled `quarantine: "true"` and lists both policy
types with no rules, so it denies all ingress and all egress for that Pod. It
is the script's `quarantine.yaml`, which the transcript does not print:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: p18-12-quarantine
  namespace: p18-12-app
spec:
  podSelector:
    matchLabels:
      quarantine: "true"
  policyTypes: ["Ingress", "Egress"]
```

```bash
kubectl apply -f "<tmp>/p1812.uj7rfC/quarantine.yaml"
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io/p18-12-quarantine created
```

```bash
kubectl label pod web -n p18-12-app quarantine=true
```

<!-- gate: output -->
```
pod/web labeled
```

The check that follows reports the Pod cannot reach the pool. It does not
confirm the quarantine on its own. Talon's egress policy for `web` was already
in place, and it allows egress to loopback only, so the lookup of the pool's
service name fails on DNS before the quarantine matters. The check would pass
with no quarantine applied. It shows that `web` was cut off, not which policy
cut it. Step 28a above is the check that isolates the quarantine.

<!-- gate: output -->
```
the pool is unreachable from web: nc exit=1
check ok: the quarantined Pod cannot reach the pool
```

**Capture before deleting.** The responder keeps the Pod object, its log and
its events before the Pod is deleted. The next command writes all three to the
evidence directory:

```bash
kubectl get pod web -n p18-12-app -o yaml > "<tmp>/p1812.uj7rfC/evidence/pod.yaml"; kubectl logs web -n p18-12-app > "<tmp>/p1812.uj7rfC/evidence/container.log" 2>&1; kubectl get events -n p18-12-app --sort-by=.lastTimestamp > "<tmp>/p1812.uj7rfC/evidence/events.txt" 2>&1
```

Next an ephemeral debug container shares the `app` container's process
namespace, so the responder can see the process list, the open connections
and the dropped file. It uses the `restricted` debug profile, the same BusyBox
image pinned by digest, and a custom file that sets a numeric non-root user
(the script's `debug-custom.json`, not printed in the transcript):

```json
{ "securityContext": { "runAsUser": 10001, "runAsGroup": 10001 } }
```

The earlier recordings attached to the container with `-i` and wrote an empty
file. The script now tries that once and records what it got, then tries a
second way that does not attach: it starts the container, waits for it to
finish and reads its log.

```bash
timeout 90 kubectl debug web -n p18-12-app -i -q -c forensics-attach --image="docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" --target=app --profile=restricted --custom="<tmp>/p1812.uj7rfC/debug-custom.json" -- sh -c 'ps; echo ---; netstat -tn; echo ---; ls -l /proc/1/root/tmp'
```

<!-- gate: output -->
```
exit=0 stdout=0 bytes stderr=0 bytes
```

The attached command exited 0 and printed nothing: no bytes on stdout, none
on stderr. The transcript gives no reason, so the chapter gives none. The
second attempt runs the same commands in a container named `forensics`:

```bash
kubectl debug web -n p18-12-app -q -c forensics --image="docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" --target=app --profile=restricted --custom="<tmp>/p1812.uj7rfC/debug-custom.json" -- sh -c 'ps; echo ---; netstat -tn; echo ---; ls -l /proc/1/root/tmp'
```

The script polls the container's state every 2 seconds and reads its log into
`debug.txt`. The script's check fails if that file is empty:

<!-- gate: output -->
```
debug container state: Completed (after 2.09 s)
```

```bash
kubectl logs web -n p18-12-app -c forensics > "<tmp>/p1812.uj7rfC/evidence/debug.txt" 2>&1; wc -c < "<tmp>/p1812.uj7rfC/evidence/debug.txt" | awk '{print $1, "bytes"}'
```

<!-- gate: output -->
```
848 bytes
check ok: the debug capture is not empty
```

The file is not empty. Its first lines are what the responder wanted. The
process list shows `sleep 7200`, the `app` container's own process, as PID 1,
which confirms the debug container shares its process namespace. The `ls`
of `/proc/1/root/tmp` reaches the `app` container's `/tmp`, and the dropped
file is in it:

```bash
cut -c1-120 "<tmp>/p1812.uj7rfC/evidence/debug.txt" | head -24
```

<!-- gate: output -->
```
PID   USER     TIME  COMMAND
    1 10001     0:00 sleep 7200
# ...
---
Active Internet connections (w/o servers)
Proto Recv-Q Send-Q Local Address           Foreign Address         State       
# ...
---
total 1000
# ...
-rwxr-xr-x    1 10001    10001      1013320 Dec 12 04:07 xmrig
```

The connection table lists three sockets in `TIME_WAIT` to port 8080 of one
ClusterIP, and none to a pool port. Port 8080 is the pager's Service port in
this lab, so they are most likely the lab's own checks. The transcript does
not resolve the address, so that is a reading and not a record.

The dropped file is copied out of the container with `kubectl cp`:

```bash
kubectl cp -n p18-12-app -c app web:/tmp/xmrig "<tmp>/p1812.uj7rfC/evidence/xmrig" 2>&1 | tail -2; ls -l "<tmp>/p1812.uj7rfC/evidence/xmrig" | awk '{print $5, "bytes"}'
```

<!-- gate: output -->
```
tar: removing leading '/' from member names
1013320 bytes
```

The copied file is 1013320 bytes. The hashes are written at capture time and
checked afterwards, so a changed file would fail:

```bash
(cd "<tmp>/p1812.uj7rfC/evidence" && sha256sum pod.yaml container.log events.txt debug.txt xmrig > SHA256SUMS && cat SHA256SUMS | awk '{print substr($1,1,16) "...", $2}' && sha256sum -c SHA256SUMS)
```

<!-- gate: output -->
```
dc2dbab128bf0e0a... pod.yaml
e3b0c44298fc1c14... container.log
52e8bdc1d81130c3... events.txt
b78c4a29e009ffe7... debug.txt
f060103f9d9c62ab... xmrig
pod.yaml: OK
container.log: OK
events.txt: OK
debug.txt: OK
xmrig: OK
```

The `e3b0c44298fc1c14...` prefix is the SHA-256 of an empty file, so
`container.log` is empty. That is expected, because the Pod only runs `sleep`.
`debug.txt` has its own hash this time, because the capture worked. The
hashes verify an empty file as faithfully as a full one, so a hash proves that
evidence has not changed, and it does not prove the evidence was captured.
That is why the script now checks that `debug.txt` is not empty before it
hashes the file. Check that each file is not empty before you trust the hash
list.

**Hash triage.** The dropped file is compared with the BusyBox in the same
image, read from the `legit` Pod:

```bash
echo "dropped file: $(sha256sum "<tmp>/p1812.uj7rfC/evidence/xmrig" | awk '{print substr($1,1,16)}')..."
echo "image busybox: $(kubectl exec -n p18-12-naive legit -- sha256sum /bin/busybox | awk '{print substr($1,1,16)}')..."
```

<!-- gate: output -->
```
dropped file: f060103f9d9c62ab...
image busybox: f060103f9d9c62ab...
```

The two hashes match. The "miner" is BusyBox renamed to `xmrig`, which fits
the `xmrig: applet not found` line from the attack. BusyBox picks its applet
by the name it was called, and `xmrig` is not one of them. Nothing mined. The
report should say that the dropped file is BusyBox, not a miner. A hash match
against a known-good binary is the cheapest triage there is. The transcript's
check line confirms that the hashes verify:

<!-- gate: output -->
```
check ok: the evidence hashes verify
```

The runbook also cordons the node, so that nothing new schedules on it while
it is examined. The script skips that step, with a comment, because this
cluster has one node. Container checkpointing is another capture a runbook can
call for. Neither ran, and both are under [Cited, not run](#cited-not-run).

**Recover.** The responder deletes the Pod, removes both policies, and starts
a clean Pod from the same manifest:

```bash
kubectl delete pod web -n p18-12-app --wait=true --timeout=90s
```

<!-- gate: output -->
```
pod "web" deleted from p18-12-app namespace
```

```bash
kubectl delete networkpolicy p18-12-quarantine web -n p18-12-app --ignore-not-found
```

<!-- gate: output -->
```
networkpolicy.networking.k8s.io "p18-12-quarantine" deleted from p18-12-app namespace
networkpolicy.networking.k8s.io "web" deleted from p18-12-app namespace
```

```bash
kubectl apply -f "<tmp>/p1812.uj7rfC/lab.yaml" 2>&1 | grep 'pod/web'
```

<!-- gate: output -->
```
pod/web created
```

```bash
kubectl wait --for=condition=Ready pod/web -n p18-12-app --timeout=180s
```

<!-- gate: output -->
```
pod/web condition met
```

The step then checks that the replacement Pod reaches the pool again:

<!-- gate: output -->
```
check ok: the replacement Pod reaches the pool again
```

**Timeline.** Step 30 lays the times against the NIST CSF 2.0 functions:
Detect, Respond and Recover. The labels follow [NIST SP 800-61 Rev.
3](https://csrc.nist.gov/pubs/sp/800/61/r3/final), a CSF 2.0 community profile
for incident response. It is final, dated April 2025, and supersedes Rev. 2
(2012).

<!-- gate: output -->
```
event                      t+ (s)    NIST CSF 2.0 function
attack starts              0.0       -
Falco alert (Critical)     0.24      Detect
pager stand-in paged       0.39      Detect
Talon cut the egress       0.44      Respond (automated)
responder acknowledges     0.44      Respond
quarantine verified        20.68     Respond (contain)
evidence hashed            23.28     Respond (collect)
replacement Pod serving    56.91     Recover

MTTD  (attack start to alert):               0.24 s
MTTR  (alert to contained, this drill):      20.43 s
alert to recovered:                          56.67 s
one sample from a scripted responder; a person adds time to read the page and decide
```

Read the three figures with their labels. MTTD is the time from the attack to
the Critical alert, 0.24 s. The transcript labels 20.43 s "MTTR (alert to
contained)", but it is the time from the alert to the responder's own check
that the Pod cannot reach the pool. Call it alert to responder-verified
containment. By the chapter's own definition of MTTR, alert to contained, the
drill contained the Pod sooner: Talon cut the egress at 0.44 s, 0.20 s after
the alert (0.44 minus 0.24). That is the automated containment time. The
20.43 s covers the scripted responder's steps, and as the note after the
quarantine says, its check could not tell the quarantine from Talon's policy,
which is why step 28a tests the quarantine on its own. The last figure,
56.67 s, runs from the alert to the replacement Pod serving
the pool again. The Falco alert, the page and the Talon cut all came within
0.5 s of the attack.

These numbers come from one sample, from a scripted responder. A person adds
time to read the page and decide what to do, so for a human responder the
20.43 s figure is a lower bound, not an estimate. The 0.20 s of automated
containment holds only while Talon's rule is right, and a false positive turns
it into an outage. The Falco, pager and Talon
times do not depend on the responder. One sample has no spread, and a drill
like this one needs repeating, with people in the loop, before the figures
mean anything about a team. The transcript's last check is that the drill
measured a detection time at all:

<!-- gate: output -->
```
check ok: the drill measured a detection time
```

**Clean up (step 31).** The cleanup removes the three Helm releases, the CRDs
and the lab namespaces:

```bash
helm uninstall falco -n p18-12-falco --wait --timeout 3m
helm uninstall falco-talon -n p18-12-response --wait --timeout 3m
helm uninstall tetragon -n p18-12-tetragon --wait --timeout 3m
```

<!-- gate: output -->
```
release "falco" uninstalled
# ...
release "falco-talon" uninstalled
# ...
release "tetragon" uninstalled
```

```bash
kubectl delete crd tracingpolicies.cilium.io tracingpoliciesnamespaced.cilium.io podinfo.cilium.io --ignore-not-found
```

<!-- gate: output -->
```
customresourcedefinition.apiextensions.k8s.io "tracingpolicies.cilium.io" deleted
customresourcedefinition.apiextensions.k8s.io "tracingpoliciesnamespaced.cilium.io" deleted
```

```bash
kubectl delete namespace p18-12-falco p18-12-tetragon p18-12-response p18-12-app p18-12-guarded p18-12-naive --wait=false
```

<!-- gate: output -->
```
namespace "p18-12-falco" deleted
namespace "p18-12-tetragon" deleted
namespace "p18-12-response" deleted
namespace "p18-12-app" deleted
namespace "p18-12-guarded" deleted
namespace "p18-12-naive" deleted
```

After 50 seconds, no lab namespaces remain. The ClusterRole check, which greps
for `falco` and `tetragon` names, finds none:

<!-- gate: output -->
```
lab namespaces left after 50 seconds: 0
# ...
0
```

## Cited, not run

The lab ran every step in this chapter. The items below are what the run did
not show, or showed only in part. Nothing in this chapter ran on a cloud
account. Each item gives its upstream source and the reason it did not run.

- **Stratus `k8s.persistence.create-admin-clusterrole`, to completion (step
  11).** It looks for the ServiceAccount token Secret, type
  `kubernetes.io/service-account-token`, after it creates a ClusterRole, a
  ServiceAccount and a binding. The Kubernetes docs call that Secret "a legacy
  mechanism that provides long-lived ServiceAccount credentials to Pods" and
  recommend the TokenRequest API instead, and Kubernetes no longer creates the
  Secret automatically, so the technique waits. The lab ran it with a 25 s
  timeout, and the technique stopped after it created the three objects.
  Sources: the [Secret
  docs](https://kubernetes.io/docs/concepts/configuration/secret/) and the
  Stratus [create-admin-clusterrole page][stratus-cac].
- **Baseline values for Falcosidekick, the falcoctl init container and the
  Tetragon operator.** The three need no privilege, and their charts expose
  security values for them. The lab did not set them and did not re-run with
  them, so those components ran without `allowPrivilegeEscalation: false`, a
  dropped capability set, `runAsNonRoot` or (for the operator) a seccomp
  profile, inside two privileged namespaces. The Tetragon operator values are
  `tetragonOperator.podSecurityContext` and
  `tetragonOperator.containerSecurityContext` ([Tetragon
  values][tetragon-values]). Treat this as an exception in the registry, not
  as a pass.
- **The attached `kubectl debug` capture.** The attached command in the Quick
  Reference exited 0 and wrote no bytes in this run. The capture that worked
  runs the container to the end and reads its log. The transcript gives no
  reason for the empty attach, and no further run tried to find one.
- **Cordoning the node and checkpointing the container during response.** The
  game day skips the cordon, because the cluster has one node. Container
  checkpointing needs the `ContainerCheckpoint` feature gate, which is Beta
  since v1.30 and on by default, and a CRI runtime that implements it. A
  checkpoint holds all memory pages, so the file is as sensitive as the memory
  it captured. Source: [the kubelet checkpoint
  API](https://kubernetes.io/docs/reference/node/kubelet-checkpoint-api/).
- **Tetragon's Override action.** Sigkill ends the process that made the call.
  Override stops the operation itself, and it needs a kernel compiled with
  `CONFIG_BPF_KPROBE_OVERRIDE`. The host's kernel config shows that option set
  (step 24), but only Sigkill ran. Sources: [Tetragon enforcement][tg-enforce]
  and [selectors][tg-selectors].
- **The other six Kubernetes techniques in Stratus.** Stratus lists eight, and
  the lab ran two, because they need no warm-up. The other six are
  `hostpath-volume`, `nodes-proxy`, `privileged-pod`, `create-token`,
  `create-client-certificate` and `steal-serviceaccount-token`. Stratus says
  it is meant for a sandbox account, and `steal-serviceaccount-token` warms up
  a namespace, a ServiceAccount and a Pod through Terraform before it runs.
  Source: [Stratus Kubernetes techniques][stratus-kt].

## How it works under the hood

Falco's `modern_ebpf` engine reads system calls inside the kernel. It loads
eBPF programs, which pass each event to Falco in user space. The container
plugin enriches each event with the container and Pod it came from, so a rule
can name the container, the image and the namespace. Falco 0.45.2 lists four
engines in its `falco.yaml`: kmod, modern_ebpf, replay and nodriver. The lab
runs the modern engine.

Audit events take a different path. The k8saudit plugin reads Kubernetes audit
events from a webhook, from a file it follows with a `file://` path, or from a
plain path that it reads once. The plugin's `open_params` picks the mode. The
official k8saudit ruleset also needs the json plugin, because the json plugin
extracts the fields the rules compare, such as `ka.verb`, `ka.user.name`,
`ka.target.resource` and `ka.req.binding.role`.

Falcosidekick takes each alert and fans it out to the outputs that are
configured. In the lab, one output is a pager stand-in and another is Falco
Talon. Talon matches each alert against its rules, using the rule name and the
output fields, and then runs the actionners of every rule that matched. The
`kubernetes:networkpolicy` actionner creates an Egress-only NetworkPolicy. It
names the policy after the Pod's owner, which is the ReplicaSet, DaemonSet or
StatefulSet, or after the Pod when there is no owner. It selects Pods by the
owner's labels, and it fails when those labels are empty. An owner with
several replicas is isolated as a whole, so one shell in one replica cuts
egress for all of them.

Tetragon works below the rule layer. It attaches kprobes, which are hooks on
kernel functions, to the functions that a tracing policy names. A
`TracingPolicyNamespaced` applies only to Pods in its own namespace. Tetragon
implements this filtering in the kernel through eBPF, and copying only the
relevant events to user space keeps the overhead down ([k8s
filtering][tg-filter]). When a selector matches and its action is `Sigkill`,
the kernel code ends the process that made the call, synchronously. That does
not undo what the call already did, and it does not always stop the operation.
The operation stops only with `Override`, which needs
`CONFIG_BPF_KPROBE_OVERRIDE` ([enforcement][tg-enforce]).

Why does a policy that only reports cost less than one that acts? A reporting
rule adds an event to a stream, and a bad rule costs a noisy log. An acting
rule changes the running system, so it has to be right about its target before
it runs. A wrong `Sigkill` ends a process that was doing real work. A wrong
Talon cut takes the egress of every replica of an owner. An actionner also
needs RBAC in the cluster, and that RBAC is itself a grant that an attacker
could use. So the cost of an action shows up as false positives and outages,
not only as CPU. In the lab, a harmless maintenance shell in a namespace with
an isolate-on-shell rule cut the egress of a legitimate Pod, and the Pod could
not resolve its service name until the policy was deleted (Part 6).

## Production notes

> **In production:** Never page on a default ruleset unreviewed. The default
> rules are broad, and in the lab they raised 36 alerts before any action, 14
> of them Critical. The pager's count (25 pages against 11 from the lab's
> rules) suggests those Critical alerts paged. Start with the rules you have
> tested, route the rest to a log, and promote a rule to a page only after its
> false positives are known.

> **In production:** Keep Talon in `dry_run` for weeks, and read its log every
> day. A dry-run line shows what the rule would have done, and it is the
> cheapest test you will get. Turn a rule on only after its dry-run lines
> match the incidents you expected.

> **In production:** Give Talon the RBAC it needs and nothing else. The
> chart's defaults grant delete on namespaces, secrets, roles, clusterroles
> and configmaps. The lab sets those to `null` in its values. Keep the rights
> the networkpolicy actionner needs, in the namespaces where its rules apply.
> The chart's default install uses leases for leader election, so leases stay
> in the grant. The lab's post-renderer sets `leader_election` to `false`, so
> in the lab's own install the lease rights are unused and could be dropped.

> **In production:** Treat `allow_cidr` and DNS as one decision. The default
> `allow_cidr` is `0.0.0.0/0`, which allows all IPv4 egress, so a rule with no
> parameters isolates nothing. A narrow list that leaves out the cluster DNS
> service breaks name lookups inside the Pod, and the lab showed exactly that:
> after the cut, the Pod could not resolve its service name. Decide whether
> the resolver stays reachable, using `allow_cidr` or `allow_namespaces`, and
> test a lookup from inside the Pod in dry run before you enforce. The lab
> tested neither option.

> **In production:** Isolation on a false positive is an outage. A rule that
> cuts egress for a Pod on any shell will cut egress for a person who runs one
> maintenance command, and in the lab it did so on a harmless `echo`. The fix
> is in the rule review, not in the responder. Before a rule acts, ask which
> legitimate workload would trip it, and write that answer next to the rule.

> **In production:** Check Tetragon's needs per node pool. The Sigkill action
> needs support for large BPF programs, normally kernel 5.3 and later, and
> Override needs `CONFIG_BPF_KPROBE_OVERRIDE`. The lab's script also lists BTF
> as a requirement of its host, and the chart runs with `hostNetwork: true`,
> which the chart's values say is required for process visibility. Read the
> Tetragon docs for your version's requirements before you write an enforcing
> policy.

> **In production:** The agents are the most privileged workloads in the
> cluster, so give them their own namespaces and a registry entry. Tetragon
> adds SYS_ADMIN, SYS_PTRACE, SYS_RESOURCE, DAC_OVERRIDE and SYSLOG, and sets
> the AppArmor profile to Unconfined. Falco asks for BPF, PERFMON, SYS_PTRACE
> and SYS_RESOURCE and mounts host paths. The Pod Security Standards forbid
> those below `privileged`: hostPath, host networking, and capabilities
> outside the baseline's allowed list, such as BPF, PERFMON, SYS_PTRACE,
> SYS_RESOURCE, SYS_ADMIN and SYSLOG. Label each namespace at the lowest level that
> works, and put the exception in the one registry with its reason and an
> expiry within 12 months. The lab's two entries expire on 2027-06-30. The
> chart's default Tetragon export deny list also drops `kube-system` events,
> so a rule for a `kube-system` workload sees nothing until you change that
> list.

> **In production:** On a managed cluster you do not run the API server, so
> the audit log is the provider's control-plane logging, if you turn it on.
> The k8saudit plugin reads a webhook or a followed file, so those logs have
> to reach one of them. The incident steps that follow an audit alert are in
> [15.10][p-15-10], and the runtime controls for the same cluster are in
> [14.13][p-14-13].

> **In production:** Keep rule lists in review. A rule is code. It needs an
> owner, a test that fires it on a replayed event, and a route for its alerts.
> Remove a rule that nobody owns, and re-test the rules after each Falco,
> plugin or ruleset upgrade. The lab's audit rules have the test, in steps 6
> and 7, and a second one against a real audit log in step 12.

> **In production:** Hash evidence at capture time, and check that each file
> holds something. The hash list of the earlier recordings verified an empty
> `debug.txt` without complaint, and the script now fails on an empty
> capture. Measure MTTD and MTTR from drills, not from guesses, and say what
> counts as contained. The lab's timeline gives an MTTD of 0.24 s, automated
> containment 0.20 s after the alert, and 20.43 s from the alert to the
> responder's verified containment, for one drill, from a scripted responder.
> Use the figures to show the pipeline works. They are not a service target.

## Quick Reference

Compile a rules file against the plugins it uses, from the Falco image pinned
by digest. Mount a directory that holds `falco.yaml`, `rules.yaml` and the
plugins at `/w`, read-only:

```bash
docker run --rm --entrypoint falco -v "$PWD/falco-audit:/w:ro" "docker.io/falcosecurity/falco:0.45.2@sha256:1562a643953f938e02f47319b5214d93a235f11f646d60e9b8a516fd5a64698e" -c /w/falco.yaml -V /w/rules.yaml
```

Check the Falco pods and what they loaded:

```bash
kubectl logs -n p18-12-falco ds/falco -c falco 2>/dev/null | grep -iE 'Falco version|Loading rules|Loaded|engine|priority' | head -6 | cut -c1-180
```

List the Tetragon tracing policies from inside the agent:

```bash
kubectl exec -n p18-12-tetragon ds/tetragon -c tetragon -- tetra tracingpolicy list 2>&1 | cut -c1-160
```

List the NetworkPolicies in a namespace, which shows what Talon has cut:

```bash
kubectl get networkpolicy -n p18-12-app --no-headers | awk '{print $1}'
```

Debug a Pod with the `restricted` profile, sharing a container's process
namespace. The lab's Pod is `web`, and the container is `app`. **The attached
form of this command, with `-i`, exited 0 and wrote no bytes in the lab
run, and the cause is unknown.** The form that worked starts the container
without attaching, waits for it to finish and reads its log. Confirm the
output file is not empty with `test -s` before you trust either form:

```bash
kubectl debug web -n p18-12-app -q -c forensics --image="docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" --target=app --profile=restricted --custom="<tmp>/p1812.uj7rfC/debug-custom.json" -- sh -c 'ps; echo ---; netstat -tn; echo ---; ls -l /proc/1/root/tmp'
# wait until the container has terminated, then:
kubectl logs web -n p18-12-app -c forensics > "<tmp>/p1812.uj7rfC/evidence/debug.txt" 2>&1; test -s "<tmp>/p1812.uj7rfC/evidence/debug.txt" || echo "debug.txt is empty: the capture failed"
```

Hash an evidence folder, and check that no file is empty before you trust the
list (an earlier recording's `debug.txt` was empty):

```bash
(cd "<tmp>/p1812.uj7rfC/evidence" && sha256sum pod.yaml container.log events.txt debug.txt xmrig > SHA256SUMS && sha256sum -c SHA256SUMS && find . -type f -empty)
```

A Falco rule built on the default macros. It is a fragment for a rules file,
so it has no `kind:` line, and it needs the default ruleset loaded for
`spawned_process` and `container`:

```yaml
- rule: Shell spawned in app container
  desc: A shell started in a container of an application namespace.
  condition: spawned_process and container and proc.name in (sh, bash)
  output: "Shell spawned in app container (cmd=%proc.cmdline)"
  priority: WARNING
  tags: [p18-12, container, mitre_execution, T1059.004]
```

The Talon action and the dry-run rule the lab used, as a fragment of
`rulesOverride`. The action allows only loopback, so it cuts all egress. A
rule with no `allow_cidr` would allow everything:

```yaml
- action: Cut egress
  description: Replace the Pod's egress with one rule that allows only loopback.
  actionner: kubernetes:networkpolicy
  parameters:
    allow_cidr:
      - "127.0.0.1/32"

- rule: Would isolate on a shell
  description: The same action on a noisy rule, in dry run, to see what it would have done.
  dry_run: "true"
  match:
    rules:
      - P1812 Shell spawned in app container
    output_fields:
      - k8s.ns.name=p18-12-app
  actions:
    - action: Cut egress
```

The Tetragon policy of Part 5 is the reference for a `TracingPolicyNamespaced`
that enforces. Run it in a namespace of its own first.

Checklist for a detection rule:

- [ ] The rule has an ID tag, such as `p18-12` in its tags, and an ATT&CK tag.
- [ ] The rule has a test that fires it on a replayed event, and one that must
      stay silent.
- [ ] The rule has a route: where its alerts go, the log, the pager or Talon.
- [ ] The rule has an owner, named in the rule file or in its review.
- [ ] An action rule runs in `dry_run` first, for weeks, and its log has been
      read before it is turned on.

## Test your understanding

**1. A Talon rule has no `allow_cidr` parameter. Why does its isolation do
nothing?**

<details markdown="1">
<summary>Answer</summary>

The default `allow_cidr` is `0.0.0.0/0`. That range covers every IPv4 address,
so the egress policy allows all outbound IPv4 traffic. The Pod keeps its egress and
the cut does nothing. This is a security gap as much as a bug: the control
looks active in the log while the Pod stays open. Give `allow_cidr` a narrow
list, decide whether the resolver stays reachable, and test in dry run.

</details>

**2. What does `Sigkill` not guarantee, and what does `Override` need?**

<details markdown="1">
<summary>Answer</summary>

`Sigkill` ends the process that made the call. It does not guarantee that the
operation stopped, so the call's effect may already have happened. `Override`
is the action that stops the operation, and it needs a kernel compiled with
`CONFIG_BPF_KPROBE_OVERRIDE`. A responder that relies on `Sigkill` alone
should assume the side effect may have happened, and collect evidence on that
basis.

</details>

**3. A rule fired nine times in the run and never paged. Is that right?**

<details markdown="1">
<summary>Answer</summary>

It is right if the rule is at WARNING priority and the route sends WARNING to
the log, not to the pager. That is the routing the lab used for the shell
rule, which fired nine times. Nine hits from a noisy rule is a tuning question
for its owner, not a paging question. The check to make is that the rule's
priority matches what it should do. A CRITICAL rule that fired and did not
page would be the real failure.

</details>

**4. Why is one MTTR sample from a scripted responder not an SLO?**

<details markdown="1">
<summary>Answer</summary>

One sample has no spread, so it says nothing about the typical case or the
worst one. A scripted responder also has no human time to read the page and
decide, so the number is the pipeline's floor, not what a team will achieve.
An SLO needs many drills, with people in the loop, and a percentile over them.
The lab's record makes the same point: it is one sample.

</details>

**5. One row of the coverage matrix reads MISSED. Does it show a rule that
does not work?**

<details markdown="1">
<summary>Answer</summary>

Not here. The MISSED row is the first version of the pool rule, kept as a
control, against a non-blocking `curl` connect. It reads MISSED because its
macro tests `evt.rawres>=0` only, which is the gap the fixed macro closes. The
fixed rule's row for the same action reads DETECTED. In general a MISSED row
can mean the rule failed, or the test did not run, or the test was wrong, so
find out which before you act. The earlier recordings had six MISSED audit
rows that meant the replay never ran. The row is a work item either way: it
names the technique, the rule that should catch it and the source it depends
on.

</details>

**6. The evidence hashes all verified, yet one file was empty in an earlier
recording. What did the hashes prove?**

<details markdown="1">
<summary>Answer</summary>

They proved that the files had not changed since capture, and nothing about
whether the capture worked. The SHA-256 of an empty file verifies like any
other. There the `debug.txt` hash was the empty-file hash, so the process list
and connections were never captured. Look at the contents, or at least the
size, before you rely on the hash list, and treat an empty capture as a failed
step. The script now checks that `debug.txt` is not empty.

</details>

**7. Why do the Falco and Tetragon namespaces run at `privileged` while every
other lab namespace runs at `restricted`, and what keeps that honest?**

<details markdown="1">
<summary>Answer</summary>

Both agents mount host paths, add capabilities and, for Tetragon, use the host
network, and the Pod Security Standards forbid those fields below
`privileged`. The namespace labels the exception at the lowest level that
works, and the exception sits in `security/namespace-exceptions.yaml` with its
reason and an expiry, here 2027-06-30. The registry is what stops the label
from becoming permanent without anyone deciding it should. Nothing else runs
in those namespaces.

</details>

## Further reading

- Falco documentation, rules, plugins and the k8saudit plugin:
  https://falco.org/docs/
- Falco Talon, its rule format and its actionners:
  https://falco-talon.github.io/docs/
- Tetragon documentation, tracing policies and enforcement:
  https://tetragon.io/docs/
- Stratus Red Team, the Kubernetes attack techniques:
  https://stratus-red-team.cloud/attack-techniques/kubernetes/
- MITRE ATT&CK, the Containers matrix:
  https://attack.mitre.org/matrices/enterprise/containers/
- NIST SP 800-61 Rev. 3, incident response recommendations:
  https://csrc.nist.gov/pubs/sp/800/61/r3/final

[sidekick-config]: https://github.com/falcosecurity/falcosidekick/blob/2.32.0/config_example.yaml
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[tg-example]: https://raw.githubusercontent.com/cilium/tetragon/main/examples/quickstart/file_monitoring_enforce.yaml
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[stratus-cac]: https://stratus-red-team.cloud/attack-techniques/kubernetes/k8s.persistence.create-admin-clusterrole/
[p-14-13]: ../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md
[p-15-10]: ../15-day-to-day-production-ops/10-incident-response-and-on-call.md
[p-05-08]: ../05-security/08-audit-detection-and-incident-response.md
[tg-filter]: https://tetragon.io/docs/concepts/tracing-policy/k8s-filtering/
[tg-selectors]: https://tetragon.io/docs/concepts/tracing-policy/selectors/
[tg-enforce]: https://tetragon.io/docs/concepts/enforcement/
[tg-enforce-gs]: https://tetragon.io/docs/getting-started/enforcement/
[actionners]: https://falco-talon.github.io/docs/actionners/list/
[rules]: https://github.com/falcosecurity/falco-talon/blob/v0.3.0/rules.yaml
