# 07: Admission control and policy as code

> Admission is the last check before the API server stores an object, and it
> is the one place every create and update passes through. This chapter shows
> what it can refuse that Pod Security cannot: a Service that asks for an
> external IP, a Pod that forgets the baseline, an image nobody signed. It
> teaches the two built-in policy kinds first, then Kyverno as the project's
> engine, then the same rule in Rego for Gatekeeper. Last, the same rules run
> in CI before any manifest reaches a cluster.

**Estimated time:** ~65 min read · ~50 min lab (scripted, shared mode) · ~30 min
more for the engines (full mode)

**Prerequisites:** [Part 05 ch.01](01-authn-authz-rbac.md): RBAC decides who may
ask for a change · [Part 05 ch.02](02-pod-security.md): Pod Security Admission
and the `restricted` level · [Part 05 ch.03](03-supply-chain.md): image digests
and signatures · [Part 01 ch.01](../01-core-workloads/01-pods.md#baseline): the
baseline, field by field

**You'll know after this:**

- place an admission check in the request path, before or after mutation
- write a ValidatingAdmissionPolicy in CEL and bind it to namespaces
- write a MutatingAdmissionPolicy that fills a default, and say what it cannot
  change
- roll a Kyverno rule out in Audit before Enforce, and read the report
- make an admission rule check an image signature, and say what a digest does
  not prove
- write the same rule as Rego for Gatekeeper, and run it in dry-run
- run the policy's unit tests and Conftest in CI, before the cluster sees the
  object
- write an allow-list of registries, and read the refusal it prints
- add a default with a mutate rule, and a default-deny NetworkPolicy with a
  generate rule
- say what admission does when the engine is down, and recover from it
- choose between ValidatingAdmissionPolicy, Kyverno and Gatekeeper, with the
  source for each claim

<!-- tags: security, admission, policy-as-code, validating-admission-policy, kyverno, gatekeeper, mutate, generate -->

## Why this exists

[Chapter 02](02-pod-security.md) asked what a Pod may do once it runs, and
answered with Pod Security Admission at the `restricted` level. That answers one
question about one kind of object. A real cluster needs more questions answered
at the same door. Which Services may ask for an external IP? Which registry may
a Pod's image come from, and does the image carry a signature from a key the
team controls? Should a Pod that forgets the baseline get it anyway? None of
those is a Pod Security rule, and none of them can wait for a human reviewer.

Admission is where those checks run. Every create and update reaches it after
the caller has been authenticated and authorized, and before the object is
written to etcd. A check there refuses the object, or changes it, for every
client: `kubectl`, a GitOps controller, a CI job, and a token that someone
should not have. [Chapter 01](01-authn-authz-rbac.md) decided who may ask. This
chapter decides what the answer may contain.

Policy as code is the second half. A rule kept as a file can be unit-tested,
reviewed, and run in a pipeline before it reaches the cluster. The Bookstore
keeps one rule ID for each rule. The rule is written in Rego for CI, and the
cluster enforces the same rule in a form it can express, so a failure shows up
in the pull request rather than as a refused deploy.

## Mental model

A request passes through two admission phases, and the phase decides what a
check may do.

1. **Mutating admission** runs first. Built-in plugins, mutating webhooks and
   `MutatingAdmissionPolicy` may change the object. This is where a default
   goes in.
2. **Validating admission** runs second, on the object as it will be stored.
   Pod Security Admission, `ValidatingAdmissionPolicy`, and validating
   webhooks such as Kyverno and Gatekeeper may only accept or refuse. The
   [admission controllers
   page](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/)
   states the two phases in that order.

Three consequences follow. A validating check sees the defaults that a mutating
check added, so a rule can rely on them. A validating check cannot fix an
object, so a refused object has to be written again by its author. And a
mutation runs on every create it matches, so a mutation that is wrong is wrong
everywhere it matches. The lab below shows a mutation that changes a field and
leaves a volume the Pod already has, which is the limit to remember.

The four mechanisms in this chapter differ in where they run and what they can
change:

| Mechanism | Phase | Written as | Changes the object | Runs |
|---|---|---|---|---|
| `ValidatingAdmissionPolicy` | validating | CEL | no | in the API server |
| `MutatingAdmissionPolicy` | mutating | CEL | yes | in the API server |
| Kyverno `ClusterPolicy` | both | YAML patterns, plus `verifyImages` | yes | in a webhook, which can be down |
| Gatekeeper `ConstraintTemplate` | validating | Rego | no; audit reports objects that already exist | in a webhook, which can be down |

The built-in pair has no webhook to keep running, so it has no endpoint that can
time out. Kyverno covers what the pair cannot: signature checks and rules about
where an image came from. Gatekeeper is the same job written in Rego. The
Bookstore runs Kyverno, so the guide has one engine in production. The lab
installs Gatekeeper beside it to show that the rule ports, then removes it.

## Threats and controls

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A Service asks for an external IP, so traffic meant for another address lands on this workload | `ValidatingAdmissionPolicy` refuses `spec.externalIPs` in labelled namespaces | [Service external IPs](https://kubernetes.io/docs/concepts/services-networking/service/#external-ips) |
| A tag moves to a different image after review | `ValidatingAdmissionPolicy` requires a digest on every third-party image, and refuses the `latest` tag | [05.03](03-supply-chain.md) |
| A Pod runs an image nobody signed, under a digest anyone can pin | Kyverno `verifyImages` checks the signature against a key or an identity | [cosign verify](https://docs.sigstore.dev/cosign/verifying/verify/); [05.03](03-supply-chain.md) |
| A workload forgets the seccomp profile | `MutatingAdmissionPolicy` fills in `RuntimeDefault` at admission | [01.01](../01-core-workloads/01-pods.md#baseline) |
| A workload gets the default ServiceAccount token | Set `automountServiceAccountToken: false` in the manifest, and check it in CI; a policy that only changes the field does not remove the volume | [01.01](../01-core-workloads/01-pods.md#baseline) |
| A rule is enforced in the cluster and forgotten in CI, or the reverse | One rule ID, written in Rego, unit-tested, and run by Conftest in CI | [07.03](../07-delivery/03-cicd-pipeline.md) |
| A new rule breaks running workloads on the day it is applied | Kyverno `Audit` first, then `Enforce`, with the report read in between | [11.01](../11-advanced-production-patterns/01-admission-webhooks.md) for webhooks you write yourself |
| A Pod pulls an image, under a valid digest, from a registry the team does not control | A Kyverno allow-list of registries, which refuses every other source | [05.03](03-supply-chain.md) for signatures |
| The policy engine is down and its webhooks, set to `Fail`, refuse every write | A written break-glass path: delete the two resource webhook configurations, record the window, restore | [11.01](../11-advanced-production-patterns/01-admission-webhooks.md) |

## Lab: attack, harden, re-attack

**Start here directly.** From the repository root, `make lab-start CH=05.07`
makes a kind cluster of this lab's own, `p05-07`, with `restricted` as its
default, and you begin at the open namespace, which the next pages attack
([how it works](../examples/labs/README.md)). Save the files and run the
commands in `full-guide/`.
Run again on a cluster that has been used, it deletes that cluster and makes a
new one.

### Lab header

- **Tier A, two modes.** The lab runs against a kind cluster that you own. You
  name its kubectl context in `LAB_CONTEXT`, and the script refuses any other.
  `MODE=shared` runs the steps that install no engine, on one cluster.
  `MODE=full` installs Kyverno and then Gatekeeper on a cluster, one after the
  other, and removes each before the next. The full mode needs a cluster with
  internet access, because the signature checks read ghcr.io and the public
  Sigstore services, and a host with some CPU to spare, as the notes below
  show. The transcript below holds one recording of each mode, and a third
  recording of a separate script, described in the bullet "A third recording"
  below.
- **Names.** The lab prefixes its objects with `p05-07`, as in `p05-07-open`.
  This chapter drops the prefix in its text, commands and manifests, so the
  namespace is `open`, and the `p05-07-kyverno` namespace is `kyverno-demo`.
  The captured output keeps the lab's names. The first two recordings came
  from two lab clusters, with names different from the one this guide uses. The
  third came from a third cluster, and its namespaces `p05-07-policy` and
  `p05-07-generated` appear here as `policy` and `generated`, and its
  policies as `allowed-registries`, `default-data-class`, `default-deny` and
  `allowed-registries-cel`. The two policy files that the lab printed keep the
  lab's names in the blocks that show them.
- **Script and transcript.**
  [`labs/05-07.sh`](../examples/security-lab/labs/05-07.sh) runs every command
  below and deletes what it creates. Its recorded output is
  [`evidence/05-07.txt`](../examples/security-lab/evidence/05-07.txt), whose
  header lists the 16 invocations of the full mode and what each one did. Both
  clusters ran a Kubernetes v1.37.0 server, and the client is kubectl v1.37.2.
- **A third recording.**
  [`labs/05-07-kyverno.sh`](../examples/security-lab/labs/05-07-kyverno.sh),
  steps 17a to 17h at the end of the
  [transcript](../examples/security-lab/evidence/05-07.txt), covers the
  allow-list, the mutate and generate rules, the break-glass path and the
  ValidatingPolicy. It ran as one GitHub Actions run, at
  <https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48717761767>,
  on one kind cluster with one node, built from the restricted-default
  config. The versions were Kubernetes v1.37.0, kind v0.33.0, kubectl v1.37.2
  and Helm v3.22.1. Kyverno was chart 3.9.2 (app v1.19.2), with the background
  controller on, and the chart's SHA-256 was checked against the published one
  before the install. The script exited 0. Earlier runs of the script,
  made while it was written, are not kept.
- **What ran.** In the shared mode: step 0 (the tools), steps 5 and 6 (the
  attack, the policies, and the re-attack), step 12b (the API server's own
  refusal of `privileged: true` with `allowPrivilegeEscalation: false`, in a
  server dry run), step 13 (the policy checks), step 14 (the policies read
  back), and step 16 (the Kyverno and Gatekeeper charts rendered and checked
  against the cluster without being installed). In the full mode: Kyverno
  (chart 3.9.2, app v1.19.2) installed, a privileged Pod admitted in Audit and
  refused in Enforce, a `verifyImages` rule that admitted the Bookstore's signed
  catalog image at its production digest and refused an image with no
  signature, and then Gatekeeper (chart 3.23.1, app v3.23.1) with the same
  privileged rule, reporting in `dryrun` and refusing the same manifest in
  `deny`, and removed.
- **What did not run.** The Kyverno removal, in the form the script now has. It
  was run twice in an earlier form and neither run ended cleanly, and the lab
  removed what was left by hand. The section on removing an engine says what
  went wrong. The same order was later run on a runner, in the third recording.
  Nothing else in the full mode is marked not run, and the earlier
  steps that built a throwaway cluster, a lab registry and a lab signing key
  are gone from the script. The full mode never got past cluster creation with
  them, on three attempts, and the Bookstore's own signed image tests the same
  rule against a real signature. The chart fields in the shared mode were
  checked against the pulled 3.9.2 chart, and the full mode ran them.
- **What went wrong in the full mode.** The lab cluster shares a host with other
  work, and its control plane Pods had restarted often before the lab began.
  The script stops when that restart count rises and removes what it installed.
  Seven of the 16 invocations did not run to the end for that reason, or
  because the API server stopped answering. The engines also made it worse:
  the first install, with four Kyverno controllers, never became ready. The
  chapter keeps these failures instead of the one clean run, because they are
  what an engine costs a small cluster.
- **Namespaces.** `open` holds the attacks. It enforces `baseline`, the lowest
  level that admits a Pod with no `securityContext`. The recorded runs left it
  unlabelled, because their clusters had no cluster-wide Pod Security default.
  The chapter labels it so that the steps also run on a cluster whose default
  is `restricted`, as
  [00.07](../00-foundations/07-local-cluster-setup.md) builds. The last section
  of the transcript reruns the two attack Pods on such a cluster: each is
  refused in a namespace with no label and admitted in the labelled one. The
  shared run creates `open`, labels it for the policies, and deletes it at the
  end. Step 12b creates `kyverno-demo` for two dry runs and deletes it. The
  full mode
  creates `kyverno-demo`, `signed`, `kyverno` and `gatekeeper-system`. The two
  engine namespaces carry the `restricted` Pod Security label, and the charts
  ran under it without an exception.
- **What did not work the first time.** A new namespace has no `default`
  ServiceAccount for a moment, and the API server refuses Pods in it until the
  controller creates one. The script waits for it. A busybox Pod that runs
  `sleep` as PID 1 ignored the stop signal on the lab cluster, and its
  namespace stayed in `Terminating` for minutes. The final run starts from an
  empty namespace list. The automount policy changed a field and did not
  remove a volume, which the harden section below shows in detail. In the full
  mode, Kyverno's default verification type found no signature on a signed
  image, and a busybox image was refused for a lookup timeout and not for a
  missing signature. The `verifyImages` section keeps both.
- **What ran, third recording.** Step 17a installed the pinned chart after
  checking its digest. Step 17b applied the allow-list `ClusterPolicy`, refused
  a busybox Pod and admitted the pause Pod. Step 17c added a default label by
  mutation. Step 17d generated a default-deny NetworkPolicy into a new
  Namespace. Step 17e took the admission controller down, showed the requests
  that failed, and recovered it. Step 17f scaled the controller to zero and
  back. Step 17g replaced the allow-list with a `ValidatingPolicy`. Step 17h
  removed Kyverno and counted what was left. Step 17i, a later and separate
  recording, ran the block of [Removing an engine](#removing-an-engine) as the
  page prints it.
- **What did not run, third recording.** The failure path of the script's exit
  trap, the cleanup that brings a wedged engine back before the removal, was
  not exercised on the runner. `generateExisting`, `Audit` for the allow-list,
  and the Pods of a Deployment (the autogen rules) were not run. The
  break-glass steps ran only for `ClusterPolicy` and `ValidatingPolicy` rules
  that match Pods and Namespaces. The [Cited, not run](#cited-not-run) section
  lists the rest.
- **Namespaces, third recording.** `policy` holds the Pods that run the pause
  image, and `generated` is created by the generate step. Both carry the
  `restricted` label, and so does `kyverno`. The kind cluster is the one
  [00.07](../00-foundations/07-local-cluster-setup.md) builds, with `restricted`
  as the cluster-wide default as well.
- **What did not work the first time, third recording.** Run 1 tried to wedge
  the engine by scaling it to zero, and found the webhook configurations
  deleted by Kyverno itself. That led to the `Recreate` and node selector
  device in the break-glass section, and to the scale-to-zero subsection. The
  same run added a ClusterRole for the background controller, and
  `kubectl auth can-i` showed it was not needed, so the script no longer adds
  it. Run 4 got `connection refused` from the policy webhook the moment the
  Deployments were Available, so the first policy was not created and every
  later step followed from that. The script now waits until a server dry run of
  the policy passes, and each step checks its own claim. Neither earlier run is
  in the transcript, which keeps only the run that exited 0.

The versions come first, so that each claim in this header has a captured
source:

<!-- gate: output -->

```
Client Version: v1.37.2
Kustomize Version: v5.8.1
Server Version: v1.37.0
v4.1.4+g05fa379
GitVersion:    v3.1.4
Version: 1.22.0
Conftest: 0.71.1
Terraform v1.14.8
```

### Recon: the open namespace

The attacks run in a namespace with no policy. The Pod in the second attack
leaves out the baseline on purpose, so the namespace has to admit it. It
enforces `baseline`, which admits a Pod with no `securityContext`, and it
audits and warns at `baseline` too, so that the attack stays quiet. The label
is explicit because a cluster whose default is `restricted`, such as the one
[00.07](../00-foundations/07-local-cluster-setup.md) builds, refuses that Pod
in an unlabelled namespace. The registry holds an entry for it.

```sh
kubectl create namespace open
kubectl label namespace open \
  pod-security.kubernetes.io/enforce=baseline \
  pod-security.kubernetes.io/audit=baseline \
  pod-security.kubernetes.io/warn=baseline
```

Start with the Service. A Service with an `externalIPs` entry answers for that
address on every node, so a tenant who may create Services can take traffic
meant for another address. The [Service
documentation](https://kubernetes.io/docs/concepts/services-networking/service/#external-ips)
describes the field, and the lab does not send traffic to it.

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a Service that asks for an external IP. Lab cluster only.
apiVersion: v1
# The first Service, sent before any policy exists.
kind: Service
metadata:
  name: catalog-ext
  namespace: open
spec:
  selector:
    app: catalog
  ports:
    - port: 8080
      targetPort: 8080
  externalIPs:
    - 203.0.113.10
```

The address is from a documentation range that no real host should use, and the
lab sends no traffic to it. The API server admits the Service, and it warns that
the field is deprecated. Save it as `attack-service.yaml`:

```sh
kubectl apply -f attack-service.yaml
```

<!-- gate: output -->

```
Warning: spec.externalIPs is deprecated and may no longer be implemented in some clusters
service/catalog-ext created
```

The second attack is a Pod that leaves out the baseline. It has no
`securityContext`, and it does not say whether to mount a ServiceAccount token.
The API server fills in neither, so the Pod runs with the default token and no
seccomp profile.

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a Pod that leaves out the baseline. Lab cluster only.
# The default ServiceAccount token is mounted and seccomp is unset.
# The first Pod, sent before any policy exists.
apiVersion: v1
kind: Pod
metadata:
  name: forgetful
  namespace: open
spec:
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
```

The lab reads the Pod's own process status and its token directory. It does not
use the token.

Save it as `attack-forgetful.yaml`, apply it and wait for it:

```sh
kubectl apply -f attack-forgetful.yaml
kubectl -n open wait --for=condition=Ready pod/forgetful --timeout=120s
kubectl -n open exec forgetful -- sh -c 'grep Seccomp: /proc/self/status | tr "\t" " "; ls /var/run/secrets/kubernetes.io/serviceaccount/ 2>/dev/null | tr "\n" " "; echo'
kubectl -n open get pod forgetful -o jsonpath='{.spec.volumes[*].name}{"\n"}'
```

<!-- gate: output -->

```
Seccomp: 0
ca.crt namespace token 
# ...
kube-api-access-5z49c
```

`Seccomp: 0` means the process runs with no filter. The token directory is
there, so the Pod's identity is mounted and ready to use. The Pod's volumes
include a `kube-api-access` volume, which is the projected token. Neither
result is a bug. The API server did what it was asked, and nothing asked for
more.

### Harden: a policy the built-in pair can enforce

The first control is a `ValidatingAdmissionPolicy`. It is written in CEL, the
expression language the API server evaluates itself, so it needs no webhook and
no install. A policy holds the rule. A binding decides where the rule applies,
and it is a separate object, so the same policy can be bound to different
namespaces with different actions.

The policy below refuses a Service that sets `externalIPs`, in every namespace
that carries the lab label. The binding's `namespaceSelector` is what makes the
label matter. Save it as `vap-no-external-ips.yaml`:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: no-external-ips
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["services"]
  validations:
    - expression: "!has(object.spec.externalIPs) || size(object.spec.externalIPs) == 0"
      message: "a Service may not set spec.externalIPs"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: no-external-ips
spec:
  policyName: no-external-ips
  validationActions: [Deny]
  matchResources:
    namespaceSelector:
      matchLabels:
        lab-policies: "true"
```

`failurePolicy: Fail` means that an expression which cannot be evaluated refuses
the request. The alternative, `Ignore`, lets the request through, which is the
wrong default for a rule written to refuse. `validationActions: [Deny]` turns a
failed expression into a refusal. `[Audit]` or `[Warn]` would report it without
refusing.

The second policy is the digest rule. [05.03](03-supply-chain.md) explains why
a mutable tag is unsafe. A digest names the bytes, so the cluster can require
one. Save it as `vap-digest-pinned.yaml`:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: digest-pinned
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  variables:
    - name: images
      expression: "object.spec.containers + (has(object.spec.initContainers) ? object.spec.initContainers : [])"
  validations:
    - expression: "variables.images.all(c, c.image.contains('@sha256:') || c.image.startsWith('registry.example.com/bookstore/'))"
      message: "BK-POL-009: every third-party image must be pinned by digest"
      reason: Forbidden
    - expression: "variables.images.all(c, !c.image.endsWith(':latest'))"
      message: "BK-POL-009: no image may use the latest tag"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: digest-pinned
spec:
  policyName: digest-pinned
  validationActions: [Deny]
  matchResources:
    namespaceSelector:
      matchLabels:
        lab-policies: "true"
```

The rule follows the baseline rule `BK-POL-009` that CI runs. A third-party
image needs a digest, the `latest` tag is refused, and init containers are
checked as well as app containers. Images under
`registry.example.com/bookstore/` are exempt from the digest, because the
Bookstore builds them and they carry the tag its build produced.

A digest is not a signature. The rule says which bytes may run, not who made
them. The verifyImages section below deals with that gap.

The second kind of control is a `MutatingAdmissionPolicy`, which is GA in
Kubernetes 1.36. It fills in a default when the author left a field out, and
it does not overwrite a value the author set. The lab uses two. One sets the
seccomp profile to `RuntimeDefault` when the Pod does not set one. The other
sets `automountServiceAccountToken` to `false` when the Pod does not say.

Each policy runs only when a condition holds. `matchConditions` is the guard,
and the mutation is an apply configuration that the API server merges with the
server-side apply strategy. A field the apply configuration does not name is
left alone, and a field it names is set. Save the first policy and its binding
as `map-automount-off.yaml`:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata:
  name: default-automount-off
spec:
  failurePolicy: Fail
  reinvocationPolicy: IfNeeded
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: automount-unset
      expression: "!has(object.spec.automountServiceAccountToken)"
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: >-
          Object{
            spec: Object.spec{
              automountServiceAccountToken: false
            }
          }
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: default-automount-off
spec:
  policyName: default-automount-off
  matchResources:
    namespaceSelector:
      matchLabels:
        lab-policies: "true"
```

Save the second as `map-seccomp.yaml`:

```yaml
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicy
metadata:
  name: default-seccomp
spec:
  failurePolicy: Fail
  reinvocationPolicy: IfNeeded
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
  matchConditions:
    - name: seccomp-unset
      expression: "!has(object.spec.securityContext) || !has(object.spec.securityContext.seccompProfile)"
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: >-
          Object{
            spec: Object.spec{
              securityContext: Object.spec.securityContext{
                seccompProfile: Object.spec.securityContext.seccompProfile{
                  type: "RuntimeDefault"
                }
              }
            }
          }
---
apiVersion: admissionregistration.k8s.io/v1
kind: MutatingAdmissionPolicyBinding
metadata:
  name: default-seccomp
spec:
  policyName: default-seccomp
  matchResources:
    namespaceSelector:
      matchLabels:
        lab-policies: "true"
```

`reinvocationPolicy: IfNeeded` asks for the mutation to run again if a later
mutation changes the Pod. The two policies here do not depend on each other,
so the setting changes nothing in this lab. The [mutating admission policy
page](https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/)
describes it.

A default is a guess the policy makes for every Pod it matches. The seccomp
default is `RuntimeDefault` because the baseline asks for it. The policy does
not judge the workload, and a Pod that needs a different profile must set one,
which the mutation then leaves alone.

Apply the four objects, then label the attacked namespace so the bindings select
it. The labelling is the switch. The namespace did not change, and the policies
started to apply to it. The API
server needs a few seconds to start using a new policy, so the block ends
with a wait.

```sh
kubectl apply -f vap-no-external-ips.yaml -f vap-digest-pinned.yaml -f map-automount-off.yaml -f map-seccomp.yaml
kubectl label namespace open lab-policies=true
sleep 10
```

<!-- gate: output -->

```
validatingadmissionpolicy.admissionregistration.k8s.io/p05-07-no-external-ips created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p05-07-no-external-ips created
validatingadmissionpolicy.admissionregistration.k8s.io/p05-07-digest-pinned created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p05-07-digest-pinned created
mutatingadmissionpolicy.admissionregistration.k8s.io/p05-07-default-automount-off created
mutatingadmissionpolicybinding.admissionregistration.k8s.io/p05-07-default-automount-off created
mutatingadmissionpolicy.admissionregistration.k8s.io/p05-07-default-seccomp created
mutatingadmissionpolicybinding.admissionregistration.k8s.io/p05-07-default-seccomp created
# ...
namespace/p05-07-open labeled
```

### Re-attack: the same namespace, now with the policies

Run the Service attack again. A new name is needed, because applying the first
Service unchanged would not reach admission at all. Save it as `attack-service-2.yaml`:

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a Service that asks for an external IP. Lab cluster only.
apiVersion: v1
kind: Service
metadata:
  name: catalog-ext-2
  namespace: open
spec:
  selector:
    app: catalog
  ports:
    - port: 8080
      targetPort: 8080
  externalIPs:
    - 203.0.113.10
```

```sh
kubectl apply -f attack-service-2.yaml
```

<!-- gate: output -->

```
Warning: spec.externalIPs is deprecated and may no longer be implemented in some clusters
Error from server (Forbidden): error when creating "attack-service-2.yaml": services "catalog-ext-2" is forbidden: ValidatingAdmissionPolicy 'p05-07-no-external-ips' with binding 'p05-07-no-external-ips' denied request: a Service may not set spec.externalIPs
```

The refusal names the policy and the binding, and it carries the message the
policy wrote. A reader who meets this error in a cluster can find the rule in
one command, which is the point of naming it.

The digest rule is next. This Pod is complete and passes the `restricted` level.
The only thing wrong with it is the tag, and the digest rule is the control that
refuses it. Nothing else in the Pod is insecure, so it carries no marker. Save
it as `tag-only.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: tag-only
  namespace: open
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: registry.lab-registry.svc.cluster.local:5000/bookstore/catalog:lab
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f tag-only.yaml
```

<!-- gate: output -->

```
Error from server (Forbidden): error when creating "tag-only.yaml": pods "tag-only" is forbidden: ValidatingAdmissionPolicy 'p05-07-digest-pinned' with binding 'p05-07-digest-pinned' denied request: BK-POL-009: every third-party image must be pinned by digest
```

The image in that Pod names a registry that this lab does not run. The refusal
happens before any pull, so the lab needs no registry for it.

The forgetful Pod, written the same way as before, now comes back with the
policies' defaults. Read the output in two parts. The stored Pod says `false`
and `RuntimeDefault`, and the process reads `Seccomp: 2`, which is a filter.
The token volume is still there:

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a Pod that leaves out the baseline. Lab cluster only.
apiVersion: v1
kind: Pod
metadata:
  name: forgetful-2
  namespace: open
spec:
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
```

Save it as `forgetful-2.yaml`, apply it and wait for it:

```sh
kubectl apply -f forgetful-2.yaml
kubectl -n open wait --for=condition=Ready pod/forgetful-2 --timeout=120s
kubectl -n open get pod forgetful-2 -o jsonpath='{.spec.automountServiceAccountToken}{" "}{.spec.securityContext.seccompProfile.type}{"\n"}'
kubectl -n open exec forgetful-2 -- sh -c 'grep Seccomp: /proc/self/status | tr "\t" " "; ls /var/run/secrets/kubernetes.io/serviceaccount/ 2>/dev/null | tr "\n" " "; echo'
kubectl -n open get pod forgetful-2 -o jsonpath='{.spec.volumes[*].name}{"\n"}'
```

<!-- gate: output -->

```
false RuntimeDefault
# ...
Seccomp: 2
ca.crt namespace token 
# ...
kube-api-access-lwdnx
```

The volume list shows a `kube-api-access` volume on this Pod, as it did on the
attack Pod. That is the finding of this section. The automount policy changed
the field, and the Pod still carries the projected token volume, so the token
is still mounted. A policy that sets a field does not take back a volume that
is already part of the Pod. The seccomp default worked, because the kubelet
reads the seccomp field from the stored Pod, and the token did not, because
the volume is a separate part of the Pod.

The control that does work for the token is the manifest. A Pod that sets
`automountServiceAccountToken: false` itself never asks for the volume. The
baseline Pod below does exactly that, with the rest of the baseline in full.
Save it as `baseline.yaml`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: baseline
  namespace: open
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox:1.36
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```sh
kubectl apply -f baseline.yaml
kubectl -n open wait --for=condition=Ready pod/baseline --timeout=120s
kubectl -n open exec baseline -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1; echo'
```

<!-- gate: output -->

```
ls: /var/run/secrets/kubernetes.io/serviceaccount: No such file or directory
```

Check the stored object and the running process, as the lab does, not the file
in the repository. A reviewer who reads a manifest sees the fields its author
wrote. The shift-left section below is how a repository catches a Pod that
leaves them out, before it is applied.

**Check your work.** From the repository root, `make lab-check CH=05.07` tells
you which points of the built-in policies, from the open namespace to here, are
done and which are not yet. The engines below are installed and removed again,
and it does not cover them.

### Kyverno: the project's engine

The built-in pair covers defaults, shape, and a fixed set of fields. It cannot
read a signature, and it has no way to say where an image came from beyond what
the expression sees. Kyverno is the project's engine for those rules. It runs as
a webhook, so it has to be installed and kept up, which is why it is the second
choice and not the first.

The install pins the chart, and it labels the namespace `restricted` first, so
the chart's Pods must meet that level to run. The chart's metadata shows what
the pin refers to:

```sh
helm repo add kyverno https://kyverno.github.io/kyverno/ --force-update
helm show chart kyverno/kyverno --version 3.9.2 | grep -E '^(name|version|appVersion|kubeVersion):'
kubectl create namespace kyverno
kubectl label namespace kyverno pod-security.kubernetes.io/enforce=restricted
```

<!-- gate: output -->

```
appVersion: v1.19.2
kubeVersion: '>=1.25.0-0'
name: kyverno
version: 3.9.2
```

Eight `--set` flags differ from the chart's defaults, and every one of them
makes the install smaller, because the lab host was small and busy:

- `admissionController.replicas=1` and `reportsController.replicas=1`: one
  replica each. The chart warns that one admission controller is not highly
  available, and a lab does not need it to be.
- `backgroundController.enabled=false` and `cleanupController.enabled=false`:
  no background controller, which serves generate and mutate-existing rules, and
  no cleanup controller, which serves TTL cleanup. The full mode uses neither.
  The generate rule later in the chapter needs the background controller, so its
  separate install turns it on.
- `features.generateValidatingAdmissionPolicy.enabled=false` and
  `features.validatingAdmissionPolicyReports.enabled=false`: the chart switches
  both on, and they add watches on the API server.
- `admissionController.dnsConfig` with `ndots` set to `1`: a name with a dot is
  looked up as written, not after five search suffixes. The lab added it
  because lookups from the admission controller had timed out. It did not cure
  every timeout, as the verifyImages section shows, so treat it as a precaution
  and not as the fix.

```sh
helm upgrade --install kyverno kyverno/kyverno --version 3.9.2 --namespace kyverno \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set backgroundController.enabled=false --set cleanupController.enabled=false \
  --set features.generateValidatingAdmissionPolicy.enabled=false \
  --set features.validatingAdmissionPolicyReports.enabled=false \
  --set-string 'admissionController.dnsConfig.options[0].name=ndots' \
  --set-string 'admissionController.dnsConfig.options[0].value=1'
kubectl -n kyverno wait --for=condition=Available deploy --all --timeout=10m
kubectl -n kyverno get deploy
```

<!-- gate: output -->

```
NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
kyverno-admission-controller   1/1     1            1           4m
kyverno-reports-controller     1/1     1            1           4m
```

The lab does not use `helm --wait` for this install. It polls the Deployments
instead, and it checks the restart count of the control plane Pods every ten
seconds, because `--wait` cannot stop for a control plane that is falling over.
The first install ran four controllers, one replica each, with `--wait`. The
admission controller was not ready after seven minutes, and helm gave up:

<!-- gate: output -->

```
Error: resource Deployment/kyverno/kyverno-admission-controller not ready. status: InProgress, message: Available: 0/1
context deadline exceeded

FAILED: the Kyverno install did not finish
```

The reduced install passed in four of the seven times the lab ran it, and the
lab's guard stopped it in the other three because the control plane Pods of the
lab cluster restarted. The transcript keeps all of them. A webhook engine is a
dependency of every write to the API server, and on a cluster that is short of
CPU and disk, installing it was the heaviest step of this chapter.

The step 16 output of the shared run also shows that the 3.9.2 chart still
serves `kyverno.io/v1 ClusterPolicy`, and that its CRD marks the kind
deprecated. The same warning appears on every `kubectl` call that touches a
`ClusterPolicy` in this lab. It names ValidatingPolicy, MutatingPolicy,
GeneratingPolicy and ImageValidatingPolicy as the replacements, and points to a
migration guide at <https://kyverno.io/docs/guides/migration-to-cel/>. This
chapter keeps the `ClusterPolicy` form, because the pinned chart is the one the
lab installs. It uses the fields the same CRD still accepts: the rule-level
`failureAction` under `validate`, and `failureAction` under each `verifyImages`
entry. The policy-level `validationFailureAction` is deprecated in the same CRD.
A rule written for a later Kyverno release moves to one of the policy kinds the
warning names.

The shared run rendered the same chart with its default values and did not
install it. Its output is the rendered manifest count and the images the chart
names:

<!-- gate: output -->

```
80
# ...
1
# ...
image: "ghcr.io/kyverno/readiness-checker:v1.19.2"
image: "reg.kyverno.io/kyverno/background-controller:v1.19.2"
image: "reg.kyverno.io/kyverno/cleanup-controller:v1.19.2"
image: "reg.kyverno.io/kyverno/kyverno-cli:v1.19.2"
```

Those images are referenced by tag, not digest. A production install should pin
them by digest, as [05.03](03-supply-chain.md) pins third-party images. The Rego
rule `BK-POL-009` refuses a third-party image that has no digest, so a Pod built
from this chart would fail it until the tags are pinned.

### Audit before Enforce

A new rule can break workloads that already run. The safe order is Audit first:
the rule is evaluated, the result is recorded, and nothing is refused. Read the
report, fix or excuse what it shows, then switch to Enforce.

The privileged Pod below is the attack for this section. A privileged container
holds every capability and sees the node's devices. Inside a kind node that is
still a container, and its kernel is the one the node shares with the host, so
the lab does not run anything that would reach it. The Pod is admitted, and the
policy only reports it. Its node selector names a label that no node carries,
so the Pod stays Pending and its privileged container never starts, and its
image is never pulled. The image is the Bookstore catalog at the digest the
production overlay pins. The manifest carries the rest of the baseline. The one
field that is the attack is `privileged: true`. The baseline's
`allowPrivilegeEscalation: false` cannot sit beside it, so the field is left
out. The API server refuses that pair before any policy runs, as the dry run
below shows:

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a privileged container, which the Kyverno rule refuses. Lab cluster only.
apiVersion: v1
kind: Pod
metadata:
  name: escape-node
  namespace: kyverno-demo
spec:
  nodeSelector:
    lab-never-scheduled: "true"
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced
      securityContext:
        privileged: true
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Save it as `escape-node.yaml`. `escape-conflict.yaml` is a copy of it with the
line `allowPrivilegeEscalation: false` added under `privileged: true`.

The API server checks the pair before admission runs. The shared run used
busybox for the image, because a server dry run does not pull it. The recorded
run used a namespace with no Pod Security label, because its cluster had no
cluster-wide default. The commands below label the namespace `privileged`
instead, in all three modes so that the demonstration stays quiet. A cluster
whose default is `restricted` would refuse the second dry run in an unlabelled
namespace, and the label is what lets it run. The namespace holds this one
Pod, which never starts, and the registry holds an entry for it:

```sh
kubectl create namespace kyverno-demo
kubectl label namespace kyverno-demo \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
kubectl apply --dry-run=server -f escape-conflict.yaml; echo "server dry-run exit=$?"
kubectl apply --dry-run=server -f escape-node.yaml; echo "server dry-run exit=$?"
```

<!-- gate: output -->

```
namespace/p05-07-kyverno created
```

<!-- gate: output -->

```
The Pod "escape-node" is invalid: spec.containers[0].securityContext: Invalid value: {"Capabilities":{"Add":null,"Drop":["ALL"]},"Privileged":true,"SELinuxOptions":null,"WindowsOptions":null,"RunAsUser":null,"RunAsGroup":null,"RunAsNonRoot":null,"ReadOnlyRootFilesystem":true,"AllowPrivilegeEscalation":false,"ProcMount":null,"SeccompProfile":null,"AppArmorProfile":null}: cannot set `allowPrivilegeEscalation` to false and `privileged` to true
server dry-run exit=1
```

<!-- gate: output -->

```
pod/escape-node created (server dry run)
server dry-run exit=0
```

The refusal names both fields, and the second dry run, with the field left
out, is accepted. The policy names the rule with the same ID the Rego rule
uses later, so one ID follows the rule from the cluster to CI:

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: disallow-privileged
  annotations:
    policies.kyverno.io/title: Disallow privileged containers
    policies.kyverno.io/description: The Bookstore rule BK-POL-001, enforced at admission.
spec:
  background: true
  rules:
    - name: no-privileged-containers
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [kyverno-demo]
      validate:
        failureAction: Audit
        message: "BK-POL-001: privileged containers are not allowed"
        pattern:
          spec:
            containers:
              - =(securityContext):
                  =(privileged): false
```

Save it as `policy-disallow-privileged.yaml`.

The `=(...)` anchors make a field optional: a container with no
`securityContext` passes, and one that sets `privileged` must set it to
`false`. The rule sets `failureAction: Audit` under `validate`, so the policy
reports a violation and admits the Pod. The 3.9.2 CRD marks the policy-level
`validationFailureAction` as deprecated in favour of this rule-level field.

```sh
# Just after the install the webhook may still answer "connection refused".
until kubectl apply -f policy-disallow-privileged.yaml; do sleep 5; done
kubectl wait --for=condition=Ready clusterpolicy/disallow-privileged --timeout=120s
kubectl apply -f escape-node.yaml
kubectl -n kyverno-demo get pod escape-node -o jsonpath='{.metadata.name} admitted, privileged={.spec.containers[0].securityContext.privileged}{"\n"}'
kubectl -n kyverno-demo get ephemeralreports,policyreports
kubectl -n kyverno-demo get ephemeralreports -o jsonpath='{range .items[*].spec.results[*]}{.policy}{" "}{.rule}{" "}{.result}{" "}{.message}{"\n"}{end}'
```

<!-- gate: output -->

```
escape-node admitted, privileged=true
```

The Pod is admitted, which is what Audit means. The admission controller
recorded the result as an `EphemeralReport` with the source `admission`, one
failure, and the Pod as its owner. Kyverno's reports controller aggregates
those into a `PolicyReport` that lists every result for a namespace. The lab
read the reports 95 seconds after the Pod, and the table lists only the
ephemeral report. The `PolicyReport` had not been written yet, so read the
ephemeral report, which holds the policy, the rule, the result and the message:

<!-- gate: output -->

```
NAME                                                                            SOURCE      GROUP   KIND   OWNER         PASS   FAIL   WARN   ERROR   SKIP   AGE
ephemeralreport.reports.kyverno.io/5bd70a7d-fd29-4bf5-9173-eafd6752cdb8-bxzv9   admission           Pod    escape-node   0      1      0      0       0      95s
```

<!-- gate: output -->

```
p05-07-disallow-privileged no-privileged-containers fail validation error: BK-POL-001: privileged containers are not allowed. rule no-privileged-containers failed at path /spec/containers/0/securityContext/privileged/
```

That is what Audit is for. The report is the list of work a team must do before
it can move to Enforce, and a namespace with a long list is not ready.

### Enforce

Switch the same policy to Enforce, and send the same kind of Pod again. Use a
new name. The webhook takes a moment to start refusing, so the block waits
before the apply:

```sh
sed 's/name: escape-node$/name: escape-node-2/' escape-node.yaml > escape-node-2.yaml
kubectl patch clusterpolicy disallow-privileged --type json -p '[{"op":"replace","path":"/spec/rules/0/validate/failureAction","value":"Enforce"}]'
sleep 10
kubectl apply -f escape-node-2.yaml; echo "apply exit=$?"
```

`escape-node-2.yaml` is `escape-node.yaml` with its name changed. Kyverno
refuses it, with the same rule ID in the message, which is the rule that CI
runs later:

<!-- gate: output -->

```
Error from server: error when creating "escape-node-2.yaml": admission webhook "validate.kyverno.svc-fail" denied the request: 

resource Pod/p05-07-kyverno/escape-node-2 was blocked due to the following policies 

p05-07-disallow-privileged:
  no-privileged-containers: 'validation error: BK-POL-001: privileged containers are not allowed. rule no-privileged-containers failed at path /spec/containers/0/securityContext/privileged/'
apply exit=1
```

Kyverno names this webhook `svc-fail`, and the lab saw a request refused when
the webhook could not answer in time, which the verifyImages section keeps. A
rule that refuses everything proves nothing, so the lab also sent a Pod with
`allowPrivilegeEscalation: false` in place of `privileged: true`. The same
engine admitted it, and the namespace holds the Audit Pod and the compliant
one, and not the refused one:

```sh
sed -e 's/name: escape-node$/name: compliant/' -e '/^# INSECURE ON PURPOSE/d' \
  -e 's/privileged: true/allowPrivilegeEscalation: false/' escape-node.yaml > compliant.yaml
kubectl apply -f compliant.yaml
kubectl -n kyverno-demo get pods -o name
```

<!-- gate: output -->

```
pod/compliant created

$ kubectl -n p05-07-kyverno get pods -o name
pod/compliant
pod/escape-node
```

### An allow-list of registries

A digest says which bytes will run. It does not say where they came from. A
rule that admits images only from named registries is the cheap first rule on
that trust boundary. The
[verifyImages](#verifyimages-the-signature-not-only-the-digest) section below
checks a stronger property, the signature, and the allow-list does not replace
it.

The Kyverno steps in this section, in the mutate and generate section, in the
break-glass section and in the ValidatingPolicy subsection come from a third
recording, step 17a to step 17h of the transcript. It ran on its own kind
cluster, with its own Kyverno install, not on the cluster of the full mode
above. The recording ran the steps in this order: install, allow-list, mutate,
generate, break-glass, scale to zero, ValidatingPolicy, removal. This page
orders them by topic, so the notes below say where the order matters.

The install uses the same chart pin as the full mode. The recording first
pulled `kyverno-3.9.2.tgz` and checked its SHA-256 digest against
`f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e`, which is
the digest the chart repository's `index.yaml` publishes for that version.
Checking it means the bytes that install are the bytes the repository
published.

If the Kyverno of the sections above is still installed, the namespace and its
label are there already: skip the last two lines of this block, and write
`helm upgrade` for `helm install` in the next one.

```sh
helm repo add kyverno https://kyverno.github.io/kyverno/ --force-update
helm pull kyverno/kyverno --version 3.9.2 --destination .
echo "f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e  kyverno-3.9.2.tgz" | sha256sum -c -
kubectl create namespace kyverno
kubectl label namespace kyverno pod-security.kubernetes.io/enforce=restricted
```

<!-- gate: output -->

```
"kyverno" has been added to your repositories
kyverno-3.9.2.tgz: OK
```

<!-- gate: output -->

```
namespace/kyverno created
namespace/kyverno labeled
```

The install uses seven of the eight flags from the full mode. It leaves out
`backgroundController.enabled=false`, because chart 3.9.2 turns the background
controller on by default and the generate rule below needs it. It installs from
the local file that was just checked:

```sh
helm install kyverno kyverno-3.9.2.tgz --namespace kyverno \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set cleanupController.enabled=false \
  --set features.generateValidatingAdmissionPolicy.enabled=false \
  --set features.validatingAdmissionPolicyReports.enabled=false \
  --set-string 'admissionController.dnsConfig.options[0].name=ndots' \
  --set-string 'admissionController.dnsConfig.options[0].value=1' | head -n 4
kubectl -n kyverno wait --for=condition=Available deploy --all --timeout=10m
kubectl -n kyverno get deploy
```

<!-- gate: output -->

```
NAME: kyverno
LAST DEPLOYED: Fri Dec 11 05:04:29 2026
NAMESPACE: kyverno
STATUS: deployed
```

<!-- gate: output -->

```
NAME                            READY   UP-TO-DATE   AVAILABLE   AGE
kyverno-admission-controller    1/1     1            1           25s
kyverno-background-controller   1/1     1            1           25s
kyverno-reports-controller      1/1     1            1           25s
```

The chart pulls Kyverno's own images, such as
`reg.kyverno.io/kyverno/kyverno:v1.19.2`, by tag, and the lab did not override
them with digests. The chart file is pinned by digest, and so are the lab's
Pods. A production install should pin the controller images by digest too, as
[05.03](03-supply-chain.md) pins third-party images.

The recording waited until all three Deployments were Available, then waited
until a server dry run of the first policy passed. In an earlier run of the
script the policy webhook answered `connection refused` the moment the
Deployments were Available, so the first policy was not created. The lab header
says more.

The policy below is a `ClusterPolicy`, the form this chapter uses for Kyverno
while the lab pins chart 3.9.2. The [Kyverno
section](#kyverno-the-projects-engine) says that the kind is deprecated. The
next subsection shows the same rule as a `ValidatingPolicy`. The lab
namespace `policy` and its ServiceAccount `app` come first. The recording
created them before step 17b and printed nothing for them. The namespace
carries the `restricted` label for enforce, audit and warn, as every namespace
in this lab does:

```sh
kubectl create namespace policy
kubectl label namespace policy \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted
kubectl -n policy create serviceaccount app
```

The lab printed the policy file before it applied it. The block below is that
printout, so it keeps the lab's names: `p05-07-policy` is `policy` and
`p05-07-allowed-registries` is `allowed-registries` in this chapter's
commands. Save it as `policy-allowed-registries.yaml`, with those two names
changed to the chapter's. If the first apply answers `connection refused`, the
webhook is not up yet: run it again.

```sh
cat policy-allowed-registries.yaml
```

<!-- gate: output -->

```
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p05-07-allowed-registries
spec:
  background: false
  rules:
    - name: allowed-registries
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p05-07-policy"]
      preconditions:
        any:
          - key: "{{request.operation}}"
            operator: NotEquals
            value: DELETE
      validate:
        failureAction: Enforce
        message: "BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
        foreach:
          - list: "request.object.spec.initContainers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
          - list: "request.object.spec.containers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
          - list: "request.object.spec.ephemeralContainers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
```

The rule covers three lists, `initContainers`, `containers` and
`ephemeralContainers`, so a Pod that hides an image in an init container or an
ephemeral container is checked as strictly as one that does not. The pattern is
an or of two prefixes: in a Kyverno pattern `|` means or, and `*` matches zero
or more alphanumeric characters, as the [validate
page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/validate/)
states. The precondition skips `DELETE`, so that deleting a Pod is never
refused by this rule, which is the form the same page's `foreach` example uses.
`background: false` keeps the rule to admission, and `match` limits it to Pods
in `policy`. A production scope would cover every namespace except the system
ones, with the exclusions in an `exclude` block, as the default-deny rule below
does.

The message carries the ID `BK-LAB-001`, and the ValidatingPolicy below
carries `BK-LAB-002`. They use the prefix `BK-LAB`, so that neither ID is one
of the `BK-POL` rules that the [CI section](#shift-left-the-same-rules-in-ci)
runs or that [05.09](09-running-security-on-a-platform-team.md) names. A rule
keeps one ID for one rule.

The lab applies two Pods to test the rule. Both are the same full Pod, with
the baseline from [01.01](../01-core-workloads/01-pods.md#baseline): its own
ServiceAccount with no token, a `restricted` securityContext, a read-only root
with `/tmp` as an `emptyDir`, requests and a memory limit, and an image pinned
by digest. This is `allowed.yaml`, the one the rule admits. Its image is the
pause image, which declares user 65535 and needs no shell:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: allowed
  namespace: policy
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      # registry.k8s.io/pause:3.10.1, the multi-architecture index digest
      image: registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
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
```

Save it under that name.

`refused.yaml` is the same Pod with four changes. Its name is `refused`, its
user and group are 65534, its image is
`busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662`
(busybox 1.36 on docker.io, which is not on the allow-list), and it has the
line `command: ["/bin/sleep", "3600"]`, because busybox needs a command to
stay up. Neither Pod is marked insecure on purpose. Each meets the baseline,
and the only thing wrong with the refused one is its registry, which is the
point of the test. Save the changed copy as `refused.yaml`. Pod Security admits it, so only the allow-list can refuse
it.

Apply the policy, and wait for it to become ready. The first line of the output
is the deprecation warning that every `ClusterPolicy` request prints. Later
blocks cut it:

```sh
kubectl apply -f policy-allowed-registries.yaml
kubectl wait --for=condition=Ready clusterpolicy/allowed-registries --timeout=120s
```

<!-- gate: output -->

```
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
clusterpolicy.kyverno.io/p05-07-allowed-registries created
# ...
clusterpolicy.kyverno.io/p05-07-allowed-registries condition met
```

Now apply the refused Pod. This is a deliberate action, to show the control
working. The refusal comes from the webhook, and not from `kubectl`:

```sh
kubectl apply -f refused.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
Error from server: error when creating "refused.yaml": admission webhook "validate.kyverno.svc-fail" denied the request: 

resource Pod/p05-07-policy/refused was blocked due to the following policies 

p05-07-allowed-registries:
  allowed-registries: 'validation failure: validation error: BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit. rule allowed-registries failed at path /image/'
apply exit=1
```

The request was denied, so no Pod exists. The message names the policy, the
rule and the path of the failing field, `/image/`. The line `apply exit=1` is
the lab's own echo of the exit code. Next, the allowed Pod, and a check that it
runs and which image it runs:

```sh
kubectl apply -f allowed.yaml
kubectl -n policy wait --for=condition=Ready pod/allowed --timeout=120s
kubectl -n policy get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.containers[0].image}{"\n"}{end}'
```

<!-- gate: output -->

```
pod/allowed created
# ...
pod/allowed condition met
# ...
allowed registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
```

The rule matches the image string as it is written in the Pod. It does not
check a signature, and it does not say who built the image. A tag such as
`registry.k8s.io/pause:3.10.1` passes it too, and the tag can move. The digest
rule from the [Harden](#harden-a-policy-the-built-in-pair-can-enforce) section
refuses a tag where it is bound, and the verifyImages section checks the
signature. The lab ran the rule in Enforce only. Audit first, as the previous
sections teach, is still the way to roll it out. The Kyverno validate page
describes both actions.

#### The same rule as a ValidatingPolicy

The Kyverno 1.19 [overview
page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/overview/)
says that `ClusterPolicy` and `Policy` "are deprecated as of Kyverno v1.19 and
will be removed in v1.20", and that the CEL-based policy types "provide full
feature parity". Every request that touched a `ClusterPolicy` in this
recording printed the warning above. Kyverno v1.20.0 was published on
2026-11-12, and this guide did not install it, so read the release notes of the
version you run before you write a `ClusterPolicy`. The [policy
library](https://github.com/kyverno/policies/tree/main/best-practices-vpol/restrict-image-registries)
has moved this rule too: `restrict-image-registries` is now a `ValidatingPolicy`
under `best-practices-vpol`. The [migration
guide](https://release-1-19-0.kyverno.io/docs/guides/migration-to-cel/) that
the warning links to covers the move.

The recording replaced its `ClusterPolicy` with the `ValidatingPolicy` below as
its step 17g, after the break-glass steps, and ran the same refusal against it.
To follow the recording, read the break-glass section before you run this
subsection. The `ValidatingPolicy` evaluates a CEL expression in Kyverno's
webhook, in place of a YAML pattern:

```yaml
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: allowed-registries-cel
spec:
  validationActions: [Deny]
  matchConstraints:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: policy
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  variables:
    - name: containers
      expression: "object.spec.containers + object.spec.?initContainers.orValue([]) + object.spec.?ephemeralContainers.orValue([])"
  validations:
    - expression: "variables.containers.all(c, c.image.startsWith('registry.k8s.io/') || c.image.startsWith('ghcr.io/abd-ulbasit/'))"
      message: "BK-LAB-002: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
```

Save it as `vpol-allowed-registries.yaml`.

`validationActions: [Deny]` refuses, as `Enforce` did. `matchConstraints` takes
the place of `match`: a namespace selector on the `kubernetes.io/metadata.name`
label, and a rule for the operations `CREATE` and `UPDATE`, so there is no
`DELETE` precondition to write. The variable joins the three container lists,
and the `.?` form reads an optional field, with `orValue([])` giving an empty
list when a Pod has none. The validation then checks every image against the
two prefixes.

Remove the `ClusterPolicy` first, then apply the new policy and list it:

```sh
kubectl delete clusterpolicy allowed-registries
kubectl apply -f vpol-allowed-registries.yaml
kubectl get validatingpolicies
```

<!-- gate: output -->

```
# ...
clusterpolicy.kyverno.io "p05-07-allowed-registries" deleted
# ...
validatingpolicy.policies.kyverno.io/p05-07-allowed-registries-cel created
# ...
NAME                            AGE   READY
p05-07-allowed-registries-cel   0s    true
```

The listing shows `READY true`. Send the same refused Pod again, then the
allowed one, and then a new compliant Pod, `allowed-cel`, which is
`allowed.yaml` under another name. `allowed` already exists, so only
`allowed-cel` is a request that the CEL rule can admit. The first command is a
deliberate refusal again:

```sh
kubectl apply -f refused.yaml; echo "apply exit=$?"
kubectl apply -f allowed.yaml
sed 's/name: allowed$/name: allowed-cel/' allowed.yaml > allowed-cel.yaml
kubectl apply -f allowed-cel.yaml
```

<!-- gate: output -->

```
Error from server: error when creating "refused.yaml": admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy p05-07-allowed-registries-cel failed: BK-LAB-002: images must come from registry.k8s.io or ghcr.io/abd-ulbasit
apply exit=1
# ...
pod/allowed unchanged
pod/allowed-cel created
```

The refusal comes from a different webhook, `vpol.validate.kyverno.svc-fail`,
and the message is one line with the policy name first. The `allowed` Pod was
already there, so `apply` left it unchanged, and `allowed-cel` was created
through the rule. The lab then listed the webhooks in the validating
configuration:

```sh
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{"\n"}{end}'
```

<!-- gate: output -->

```
protect-generation-labels.kyverno.svc
validate.kyverno.svc-fail
vpol.validate.kyverno.svc-fail
```

On Kyverno 1.19.2 the new webhook sits in the same configuration, so the
break-glass section applies to either policy kind. The `ValidatingPolicy` is
the form to write a new allow-list in. The `ClusterPolicy` stays in the other
sections because the lab pins the chart that serves it.

### Mutate and generate

Mutate and generate are the two Kyverno rule kinds that change the cluster and
do not only refuse a request. A mutate rule changes an object while the API
server admits it, so the object is stored with the change. A generate rule
creates a second object when a trigger object appears. Kyverno's [mutate
page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/mutate/)
says that resource mutation occurs before validation, so a validating rule
sees the object with the default already in it. These steps run on the same
install as the allow-list, in `policy`, with the allow-list still in place.

#### A default label, only when it is absent

The first rule adds a default, so that an author does not have to remember it.
It adds `data-classification: internal` to a Pod that has no such label, and
leaves a Pod that sets its own value alone. The `+()` anchor does that: it sets
the value only when the key is absent, as the mutate page says.

The chapter's `MutatingAdmissionPolicy`, in
[Harden](#harden-a-policy-the-built-in-pair-can-enforce), makes the same kind
of change with no webhook. Use it when the built-in type can state the change.
Use Kyverno when the team already runs it for other rules, or when the rule
needs more than the object in front of it.

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: default-data-class
spec:
  rules:
    - name: add-data-classification
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["policy"]
      mutate:
        patchStrategicMerge:
          metadata:
            labels:
              +(data-classification): internal
```

Save it as `policy-default-label.yaml`.

The rule matches Pods in `policy` only. Apply the policy and wait for it:

```sh
kubectl apply -f policy-default-label.yaml
kubectl wait --for=condition=Ready clusterpolicy/default-data-class --timeout=120s
```

<!-- gate: output -->

```
# ...
clusterpolicy.kyverno.io/p05-07-default-data-class created
# ...
clusterpolicy.kyverno.io/p05-07-default-data-class condition met
```

The label is missing from `plain.yaml` and present in `explicit.yaml`. Both are
the `allowed.yaml` Pod above with another name, `plain` and `explicit`, and
`explicit.yaml` has one more line under its `metadata`, in `labels`:
`data-classification: public`. The lab counted the label in the two files, and
then applied both Pods and listed them with the label as a column:

```sh
sed 's/name: allowed$/name: plain/' allowed.yaml > plain.yaml
sed 's/name: allowed$/name: explicit/' allowed.yaml |
  awk '{print} /^  name: explicit$/ {print "  labels:\n    data-classification: public"}' > explicit.yaml
grep -c data-classification plain.yaml explicit.yaml
kubectl apply -f plain.yaml
kubectl apply -f explicit.yaml
kubectl -n policy wait --for=condition=Ready pod/plain pod/explicit --timeout=120s >/dev/null; kubectl -n policy get pods -L data-classification
```

<!-- gate: output -->

```
plain.yaml:0
explicit.yaml:1
# ...
pod/plain created
pod/explicit created
# ...
NAME       READY   STATUS    RESTARTS   AGE   DATA-CLASSIFICATION
allowed    1/1     Running   0          7s    
explicit   1/1     Running   0          0s    public
plain      1/1     Running   0          0s    internal
```

The `plain` Pod got `internal` from the rule, and the `explicit` Pod kept the
`public` it set itself. The `allowed` Pod has no value, because it was created
before the policy existed, and a mutate rule acts on a request as it arrives.

#### A default-deny NetworkPolicy in each new namespace

The chapter on network policies,
[02.06](../02-networking/06-network-policies.md), teaches the default-deny
policy and the allows that go on top of it. A generate rule makes the default
hard to forget: a new Namespace gets its NetworkPolicy from the policy, whoever
creates the Namespace. This section shows only that the object appears and
stays. It does not show what the policy does on the network.

Kyverno's [generate
page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/generate/)
says that Kyverno processes generate rules in a combination of the admission
controller and the background controller. The background controller writes the
object, so its ServiceAccount needs the permission. The lab asked the cluster
what that ServiceAccount may do:

```sh
kubectl auth can-i --list --as=system:serviceaccount:kyverno:kyverno-background-controller | grep -E '^Resources|networkpolicies'
```

<!-- gate: output -->

```
Resources                                               Non-Resource URLs                      Resource Names   Verbs
networkpolicies.networking.k8s.io                       []                                     []               [create update patch delete get list watch]
networkpolicies.extensions                              []                                     []               [get list watch]
```

Chart 3.9.2 already lets that ServiceAccount manage NetworkPolicies, so the lab
added no ClusterRole. The generate page says that other kinds may need more
permissions for the background controller, and this section makes no claim
about them.

The policy matches new Namespaces, skips the system namespaces and Kyverno's
own namespace, and generates a NetworkPolicy named `default-deny` into each
one. `synchronize: true` keeps the generated object in step with the rule. The
generate page says that a change to the generated object may be reverted. The
lab ran the deletion of the object, which the output below shows, and did not
run an edit.

The lab printed this file too, so the block keeps the lab's names again:
`p05-07-default-deny` is `default-deny` in the commands. Save it as
`policy-default-deny.yaml` with that name.

```sh
cat policy-default-deny.yaml
```

<!-- gate: output -->

```
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p05-07-default-deny
spec:
  rules:
    - name: default-deny
      match:
        any:
          - resources:
              kinds: ["Namespace"]
      exclude:
        any:
          - resources:
              namespaces: ["kube-system", "kube-public", "kube-node-lease", "local-path-storage", "default", "kyverno"]
      generate:
        apiVersion: networking.k8s.io/v1
        kind: NetworkPolicy
        name: default-deny
        namespace: "{{request.object.metadata.name}}"
        synchronize: true
        data:
          spec:
            podSelector: {}
            policyTypes: ["Ingress", "Egress"]
```

```sh
kubectl apply -f policy-default-deny.yaml
kubectl wait --for=condition=Ready clusterpolicy/default-deny --timeout=120s
```

<!-- gate: output -->

```
# ...
clusterpolicy.kyverno.io/p05-07-default-deny created
# ...
clusterpolicy.kyverno.io/p05-07-default-deny condition met
```

Create a new Namespace with the `restricted` Pod Security labels, as every
namespace in this lab has:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: generated
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

Save it as `generated-ns.yaml`.

```sh
kubectl apply -f generated-ns.yaml
until kubectl -n generated get networkpolicy default-deny >/dev/null 2>&1; do sleep 2; done
kubectl -n generated get networkpolicy default-deny -o jsonpath='{.metadata.name} podSelector={.spec.podSelector} policyTypes={.spec.policyTypes} managed-by={.metadata.labels.app\.kubernetes\.io/managed-by}{"\n"}'
```

<!-- gate: output -->

```
namespace/p05-07-generated created
# ...
default-deny podSelector={} policyTypes=["Ingress","Egress"] managed-by=kyverno
```

Nobody created that NetworkPolicy. The Namespace did, through the policy, and
the object carries the label `app.kubernetes.io/managed-by=kyverno`. The
`policy` namespace existed before the rule, and it was not touched:

```sh
kubectl -n policy get networkpolicy
```

<!-- gate: output -->

```
No resources found in p05-07-policy namespace.
```

Now delete the generated object, which is a deliberate action, and list the
NetworkPolicies. The second line of the first block is the lab's own note,
which the script prints after it compares the UID before and after. It is not
`kubectl` output:

```sh
kubectl -n generated delete networkpolicy default-deny
until kubectl -n generated get networkpolicy default-deny >/dev/null 2>&1; do sleep 2; done
kubectl -n generated get networkpolicy
```

<!-- gate: output -->

```
networkpolicy.networking.k8s.io "default-deny" deleted from p05-07-generated namespace
recreated by Kyverno: a new object (the UID changed)
```

<!-- gate: output -->

```
NAME           POD-SELECTOR   AGE
default-deny   <none>         0s
```

The deletion brought back a new object with a new UID, so the Namespace has its
default-deny again. Only Namespaces created after the policy get the object.
The generate page describes `generateExisting`, set inside the rule's
`generate` block, which generates into existing triggers when the policy is
created or updated. The lab did not run it, and the `policy` namespace above
shows the gap it would close.

### verifyImages: the signature, not only the digest

The digest rule says which bytes may run. It does not say that someone the team
trusts built them. [07.03](../07-delivery/03-cicd-pipeline.md) signs the
Bookstore images keyless from CI, and the identity they are signed as is the
workflow that built them, not a person and not a key. This section makes the
cluster check that identity before it admits a Pod. It uses the image the guide
really publishes, `ghcr.io/abd-ulbasit/bookstore-catalog`, at the digest the
production overlay pins. Read the digest from the rendered overlay, and check
the signature from your workstation first, with the identity from 07.03:

```sh
kubectl kustomize examples/bookstore/kustomize/overlays/prod | grep -o 'ghcr.io/abd-ulbasit/bookstore-catalog@sha256:[0-9a-f]*' | sort -u
IMAGE=ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced
ID=https://github.com/abd-ulbasit/bookstore-kubernetes-guide/.github/workflows/bookstore-pipeline.yml@refs/heads/main
DOCKER_CONFIG=$(mktemp -d) cosign verify --certificate-identity "$ID" --certificate-oidc-issuer https://token.actions.githubusercontent.com "$IMAGE" >/dev/null 2>verify.err; echo "cosign verify exit=$?"; grep -E '^(Verification for|  - )' verify.err
```

<!-- gate: output -->

```
ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced
# ...
cosign verify exit=0
Verification for ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced --
  - The cosign claims were validated
  - Existence of the claims in the transparency log was verified offline
  - The code-signing certificate was verified using trusted certificate authority certificates
```

The policy below makes the cluster ask the same question. It covers every image
in the namespace `signed`, and it names the issuer and the subject that
07.03 verifies:

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: verify-signed-images
  annotations:
    policies.kyverno.io/title: Verify image signatures
    policies.kyverno.io/description: Pods in signed run only images that the Bookstore pipeline signed.
spec:
  background: false
  webhookTimeoutSeconds: 30
  rules:
    - name: signed-by-the-pipeline
      match:
        any:
          - resources:
              kinds: [Pod]
              namespaces: [signed]
      verifyImages:
        - imageReferences:
            - "*"
          type: SigstoreBundle
          verifyDigest: true
          required: true
          failureAction: Enforce
          attestors:
            - entries:
                - keyless:
                    issuer: "https://token.actions.githubusercontent.com"
                    subject: "https://github.com/abd-ulbasit/bookstore-kubernetes-guide/.github/workflows/bookstore-pipeline.yml@refs/heads/main"
                    rekor:
                      url: https://rekor.sigstore.dev
```

Save it as `policy-verify-signed.yaml`.

`required: true` turns an image with no matching signature into a refusal,
rather than a pass with a warning. `verifyDigest: true` makes Kyverno check that
the digest in the Pod is the digest it verified, and `imageReferences: ["*"]`
puts every image in the namespace under the rule. The `issuer` and `subject`
are matched as written, so the subject is the whole string, branch included,
just as in 07.03: a signature made by the same workflow on another branch does
not match. The `rekor` block names the public transparency log, and the check
of the log entry stays on, because the pipeline's signature has an entry in it.
The fields are in the 3.9.2 CRD, and the [verify-images
overview](https://kyverno.io/docs/policy-types/cluster-policy/verify-images/overview/)
describes them.

`type: SigstoreBundle` is not decoration. The CRD lists three types, `Cosign`,
`SigstoreBundle` and `Notary`, and says `Cosign` is the default. The lab's
first run that reached the registry used the default, and Kyverno found nothing
to verify on the image that the workstation had just verified:

<!-- gate: output -->

```
  signed-by-the-pipeline: 'failed to verify image ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced: .attestors[0].entries[0].keyless: no signatures found'
```

With `type: SigstoreBundle` the same image, in the same namespace, verified. The
lab does not trace why the default type missed it. It cites the two results,
and it leaves the choice of type to the pipeline that signs: check how yours
stores its signatures before you write the rule.

The Pod below is the Bookstore catalog with the full baseline and the digest.
It carries the same node selector as before, so it is admitted and stays
Pending, and the image is never pulled:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: signed
spec:
  nodeSelector:
    lab-never-scheduled: "true"
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced
      ports:
        - containerPort: 8080
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Save it as `catalog-signed.yaml`.

```sh
kubectl create namespace signed
kubectl apply -f policy-verify-signed.yaml
kubectl wait --for=condition=Ready clusterpolicy/verify-signed-images --timeout=120s
kubectl apply -f catalog-signed.yaml
kubectl -n signed get pod catalog -o jsonpath='{.metadata.annotations.kyverno\.io/verify-images}{"\n"}'
```

The Pod is admitted, and Kyverno records its decision on the object in an
annotation:

<!-- gate: output -->

```
pod/catalog created

$ kubectl -n p05-07-signed get pod catalog -o jsonpath='{.metadata.annotations.kyverno\.io/verify-images}{"\n"}'
{"ghcr.io/abd-ulbasit/bookstore-catalog@sha256:eaa26ada0a2e1575026a5e71e74572ed0bfdde80f50012e91a7be28f0de16ced":"pass"}
```

Now the image nobody on the pipeline signed. The lab needed an image that a
cluster can reach and that carries no signature under any identity. It reads one
from the cluster: the init container image of Kyverno's own admission
controller, at the digest the node pulled. `cosign verify` with a pattern that
accepts every identity finds nothing to verify:

```sh
kubectl -n kyverno get pod -l app.kubernetes.io/component=admission-controller -o jsonpath='{.items[0].status.initContainerStatuses[0].imageID}{"\n"}'
DOCKER_CONFIG=$(mktemp -d) cosign verify --certificate-identity-regexp '.*' --certificate-oidc-issuer-regexp '.*' reg.kyverno.io/kyverno/kyvernopre@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4 >/dev/null 2>verify-unsigned.err; echo "cosign verify exit=$?"; head -n 1 verify-unsigned.err
```

<!-- gate: output -->

```
reg.kyverno.io/kyverno/kyvernopre@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4
# ...
cosign verify exit=10
Error: no signatures found
```

The Pod is the catalog Pod with that image. It has a digest, which is all the
digest rule asks for, and the rest of the baseline is the same:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: unsigned
  namespace: signed
spec:
  nodeSelector:
    lab-never-scheduled: "true"
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: reg.kyverno.io/kyverno/kyvernopre@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 50m, memory: 32Mi}
        limits: {memory: 64Mi}
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

Save it as `unsigned.yaml`.

```sh
kubectl apply -f unsigned.yaml; echo "apply exit=$?"
kubectl -n signed get pods -o name
```

Kyverno refuses it. The message says that it could not verify the image, and
that no matching signature exists. The rule worked, and the image failed it,
which is the distinction to look for when you debug a refusal:

<!-- gate: output -->

```
Error from server: error when creating "unsigned.yaml": admission webhook "mutate.kyverno.svc-fail" denied the request: 

resource Pod/p05-07-signed/unsigned was blocked due to the following policies 

p05-07-verify-signed-images:
  signed-by-the-pipeline: 'failed to verify image reg.kyverno.io/kyverno/kyvernopre@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4: .attestors[0].entries[0].keyless: sigstore bundle verification failed: no matching signatures found'
apply exit=1

$ kubectl -n p05-07-signed get pods -o name
pod/catalog
```

That is the control the chapter set out to show. A digest alone would have
admitted both Pods. The signature rule admitted the one the pipeline built and
refused the one it did not.

Two earlier runs of this step are worth keeping, because they refused a Pod for
a reason that proves nothing about signatures. The first used busybox, pinned by
digest, as the unsigned image. Kyverno refused it, and the reason it gave was a
lookup that timed out, not a missing signature:

<!-- gate: output -->

```
  signed-by-the-pipeline: 'failed to verify image docker.io/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662: .attestors[0].entries[0].keyless: Get "https://index.docker.io/v2/": dial tcp: lookup index.docker.io: i/o timeout'
```

The lookup kept timing out for Docker Hub names, with and without the `ndots`
option, while names on ghcr.io and reg.kyverno.io resolved in the later runs.
The lab did not find the cause, and it is why the lab dropped busybox for this
step. An earlier run, before the `ndots` option, showed what a webhook that
cannot finish does. The signed Pod hit the webhook's 30 second limit, and the
API server refused the Pod instead of admitting it:

<!-- gate: output -->

```
Error from server (InternalError): error when creating "catalog-signed.yaml": Internal error occurred: failed calling webhook "mutate.kyverno.svc-fail": failed to call webhook: Post "https://kyverno-svc.kyverno.svc:443/mutate/fail?timeout=30s": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
```

That refusal is the failure policy at work. It is the safe direction for a
security control, and it is also how a slow registry or a slow resolver stops a
deploy, so the production notes below say to plan for it.

The identity here is a workflow, which is the form a pipeline can keep without
holding a key. A rule that names a key instead is also possible: `keys` in
place of `keyless`, with the public key in a Secret. This chapter does not run
that form. The keyless form is what [07.03](../07-delivery/03-cicd-pipeline.md)
produces, so it is the form the cluster should check.

The rule starts in Enforce with no Audit run before it. The `signed` namespace
is new, and it holds only the Pods the lab creates, so no running workload
exists for an Audit report to find. A rule that could refuse running workloads
starts in Audit, as the privileged rule does.

### Gatekeeper: the same rule in Rego, side by side

Gatekeeper is the other common engine. It takes its rules in Rego, which is also
what OPA runs in the shift-left section below. The lab removes Kyverno first,
then installs Gatekeeper, writes the same privileged rule, and runs it in
dry-run and then in deny. Dry-run denies nothing at admission, and it reports
objects that already exist, which Kyverno's Audit mode did for the privileged
Pod. The lab keeps that Pod, so Gatekeeper finds it.

By hand, leave Kyverno installed, because the break-glass section below needs
it, and delete the two of its policies that would get in the way here. One
refuses the privileged Pod before Gatekeeper is asked, and the other puts a
default-deny NetworkPolicy into Gatekeeper's new namespace:

```sh
kubectl delete clusterpolicy disallow-privileged default-deny --ignore-not-found
```

The install follows the same pattern as Kyverno's: a restricted label first,
then a pinned chart, with one replica so the lab stays small:

```sh
helm repo add gatekeeper https://open-policy-agent.github.io/gatekeeper/charts --force-update
helm show chart gatekeeper/gatekeeper --version 3.23.1 | grep -E '^(name|version|appVersion|kubeVersion):'
kubectl create namespace gatekeeper-system
kubectl label namespace gatekeeper-system pod-security.kubernetes.io/enforce=restricted
helm upgrade --install gatekeeper gatekeeper/gatekeeper --version 3.23.1 --namespace gatekeeper-system --set replicas=1
kubectl -n gatekeeper-system wait --for=condition=Available deploy --all --timeout=10m
kubectl -n gatekeeper-system get deploy
```

<!-- gate: output -->

```
appVersion: v3.23.1
name: gatekeeper
version: 3.23.1
```

<!-- gate: output -->

```
NAME                            READY   UP-TO-DATE   AVAILABLE   AGE
gatekeeper-audit                1/1     1            1           2m30s
gatekeeper-controller-manager   1/1     1            1           2m30s
```

The chart installed under the `restricted` label with no exception. A
`ConstraintTemplate` holds the Rego. The constraint is an instance of it, with
the enforcement action and the scope:

```yaml
apiVersion: templates.gatekeeper.sh/v1
kind: ConstraintTemplate
metadata:
  name: noprivileged
spec:
  crd:
    spec:
      names:
        kind: NoPrivileged
  targets:
    - target: admission.k8s.gatekeeper.sh
      rego: |
        package noprivileged

        violation[{"msg": msg}] {
          c := input_containers[_]
          c.securityContext.privileged == true
          msg := sprintf("BK-POL-001 container %v runs privileged", [c.name])
        }

        input_containers[c] {
          c := input.review.object.spec.containers[_]
        }

        input_containers[c] {
          c := input.review.object.spec.initContainers[_]
        }
```

Save it as `gatekeeper-template.yaml`, and the constraint below as
`gatekeeper-constraint.yaml`:

```yaml
apiVersion: constraints.gatekeeper.sh/v1beta1
kind: NoPrivileged
metadata:
  name: no-privileged
spec:
  enforcementAction: dryrun
  match:
    kinds:
      - apiGroups: [""]
        kinds: ["Pod"]
    namespaces: ["kyverno-demo"]
```

The rule has two `input_containers` clauses on purpose: a privileged init
container is as dangerous as a privileged app container, and the rule must
check both. The Kyverno pattern above checks `containers` only, so the two
rules do not match exactly. That difference is real, and the shift-left rule
below checks both.

The audit lists what already exists, so it reports the Pod that Kyverno
admitted in Audit mode. The lab waits for the audit, reads the constraint's
status, and then sends the same Pod that Kyverno refused, still in dry-run:

```sh
kubectl apply -f gatekeeper-template.yaml
until kubectl get crd noprivileged.constraints.gatekeeper.sh >/dev/null 2>&1; do sleep 2; done
kubectl wait --for=condition=Established crd/noprivileged.constraints.gatekeeper.sh --timeout=120s
kubectl apply -f gatekeeper-constraint.yaml
# The audit runs about once a minute. Wait until it has counted the Pod.
until kubectl get noprivileged no-privileged -o jsonpath='{.status.totalViolations}' | grep -q '[1-9]'; do sleep 10; done
kubectl get noprivileged no-privileged -o jsonpath='{.spec.enforcementAction}{" "}{.status.totalViolations}{"\n"}'
kubectl get noprivileged no-privileged -o jsonpath='{.status.violations[0].message}{"\n"}'
kubectl apply -f escape-node-2.yaml
kubectl delete pod escape-node-2 -n kyverno-demo --wait=true
```

<!-- gate: output -->

```
dryrun 1
# ...
BK-POL-001 container app runs privileged
# ...
pod/escape-node-2 created
```

Dry-run found the one Pod and admitted the new one, as it should: it denies
nothing. Now switch the constraint to `deny` and send the same file again,
which is the manifest Kyverno refused in the Enforce section. The block waits
for the webhook to start refusing:

```sh
kubectl patch noprivileged no-privileged --type merge -p '{"spec":{"enforcementAction":"deny"}}'
sleep 10
kubectl apply -f escape-node-2.yaml; echo "apply exit=$?"
```

Gatekeeper refuses it with the same rule ID:

<!-- gate: output -->

```
Error from server (Forbidden): error when creating "escape-node-2.yaml": admission webhook "validation.gatekeeper.sh" denied the request: [p05-no-privileged] BK-POL-001 container app runs privileged
apply exit=1
```

The shared run applied the constraint's manifest to a cluster without the
Gatekeeper CRDs. kubectl could not map the kind, so it refused the manifest
before any request reached the server. A reader gets the same answer before
installing the chart:

<!-- gate: output -->

```
error: resource mapping not found for name: "p05-no-privileged" namespace: "" from "gatekeeper-constraint.yaml": no matches for kind "P05NoPrivileged" in version "constraints.gatekeeper.sh/v1beta1"
ensure CRDs are installed first
server dry-run exit=1
```

Both engines hold the same rule, under the same ID. Kyverno refused the
privileged Pod in Enforce, and Gatekeeper refused the same manifest in `deny`,
after reporting the one that already existed in `dryrun`. Keep both only while
you compare. Two engines enforcing one rule is two places to keep right.

### Choosing: ValidatingAdmissionPolicy, Kyverno or Gatekeeper

All three can refuse a request. They differ in where the check runs, which
language the rule is written in, and what else the engine does for the
cluster. The table sets them side by side on the points that matter when you
choose one. Every cell comes from the sources listed under it, and the Kyverno
pages are the 1.19 docs, the version the lab pins. Nothing in the table is a
measurement.

| | ValidatingAdmissionPolicy | Kyverno | Gatekeeper |
|---|---|---|---|
| Where it runs | In the API server, "in-process"; no webhook | A webhook (the admission controller), plus background and reports controllers | A webhook, plus audit |
| Rule language | CEL | YAML patterns in a `ClusterPolicy` (deprecated in 1.19; the 1.19 docs planned removal in 1.20, and the v1.20.0 tag still ships the CRD); CEL in a `ValidatingPolicy` and the other new kinds | Rego in a `ConstraintTemplate`; CEL is also supported, stable since v3.18 |
| Beyond validate | `MutatingAdmissionPolicy` is a separate API, stable since Kubernetes 1.36 | Mutate, generate, `verifyImages`, cleanup | Mutation (`Assign`, `AssignMetadata`, `ModifySet`, `AssignImage`; stable since v3.10), audit, external data; no generate rule in the docs read |
| Objects that already exist | Checked at admission; running objects are not revisited, as the lab showed | Background scans and reports | `audit` lists what already violates |
| When the engine is down | No webhook to lose; the API server evaluates the policy | `failurePolicy` defaults to `Fail` | `failurePolicy` defaults to `Ignore`; set `Fail` to close |
| Choose it when | A rule CEL can state, and you want no moving part | You need mutate, generate or signature checks, or you want YAML policy | You already run OPA, or you need audit and external data |

The sources are the Kubernetes pages for
[ValidatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/)
and
[MutatingAdmissionPolicy](https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/);
the Kyverno 1.19 [docs index](https://release-1-19-0.kyverno.io/docs/), [policy
types
overview](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/overview/)
and [installation
customization](https://release-1-19-0.kyverno.io/docs/installation/customization/)
pages; and the Gatekeeper [docs](https://open-policy-agent.github.io/gatekeeper/website/docs/),
[mutation](https://open-policy-agent.github.io/gatekeeper/website/docs/mutation),
[ConstraintTemplate
howto](https://open-policy-agent.github.io/gatekeeper/website/docs/howto),
[failing
closed](https://open-policy-agent.github.io/gatekeeper/website/docs/failing-closed)
and [ValidatingAdmissionPolicy
integration](https://open-policy-agent.github.io/gatekeeper/website/docs/validating-admission-policy)
pages. The lab ran Kyverno's validate, mutate, generate and `verifyImages`
rules, and Gatekeeper's validate rule. The rest of the table is cited, not run.

Start with a `ValidatingAdmissionPolicy` when CEL can state the rule. It runs
in the API server, so it has no webhook and no engine that can be down. Choose
Kyverno when you need a mutate, generate or signature rule, or want policy in
YAML. Choose Gatekeeper when the team already runs OPA, or needs audit and
external data. This is the order the chapter has followed from the start: the
built-in pair first, and an engine only for what the pair cannot do.

### Removing an engine

An engine that is removed in the wrong order can leave the cluster worse than
before. The webhook configurations are cluster objects, and each one points at
a Service in the engine's namespace. If the Service goes and the configuration
stays, every request the configuration matches fails or waits for its timeout.
The lab removes Gatekeeper in an order that leaves nothing, and checks:

```sh
kubectl delete noprivileged no-privileged
kubectl delete constrainttemplate noprivileged
helm uninstall gatekeeper --namespace gatekeeper-system --wait --timeout 4m
kubectl delete namespace gatekeeper-system --wait=true
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -iE 'gatekeeper' | xargs -r kubectl delete --ignore-not-found
kubectl get crd -o name | grep -E 'gatekeeper\.sh' | xargs -r kubectl delete --wait=true
kubectl get clusterrole,clusterrolebinding -o name | grep -iE 'gatekeeper' | xargs -r kubectl delete --ignore-not-found
kubectl delete namespace kyverno-demo --wait=true
kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io|gatekeeper\.sh'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ciE 'kyverno|gatekeeper'
kubectl get clusterrole,clusterrolebinding -o name | grep -ciE 'kyverno|gatekeeper'
kubectl get namespace -o name | grep -cE 'namespace/(kyverno|gatekeeper-system|p05-07-)'
```

<!-- gate: output -->

```
release "gatekeeper" uninstalled
# ...
namespace "gatekeeper-system" deleted
# ...
namespace "p05-07-kyverno" deleted

## nothing of either engine remains
$ kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io|gatekeeper\.sh'
0

$ kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ciE 'kyverno|gatekeeper'
0

$ kubectl get clusterrole,clusterrolebinding -o name | grep -ciE 'kyverno|gatekeeper'
0

$ kubectl get namespace -o name | grep -cE 'namespace/(kyverno|gatekeeper-system|p05-07-)'
0
```

The last four commands count what is left, and the counts are only worth
trusting when each `kubectl` call succeeded, because a failed `grep -c` prints
`0` too. The lab learned that in its Kyverno removal. The first removal used
the plain order that the Gatekeeper chart tolerates: `helm uninstall --wait`,
then the webhook configurations, then the CRDs, then the namespace. Kyverno's
chart runs a pre-delete Job, and the Job had not finished when helm gave up:

<!-- gate: output -->

```
Error: resource Job/kyverno/kyverno-scale-to-zero not ready. status: InProgress, message: Job in progress
context deadline exceeded
```

The lab then deleted the webhook configurations while the Kyverno controllers
were still running, and the controllers wrote them back. After the namespace
went, the count of Kyverno webhook configurations was not zero:

<!-- gate: output -->

```
$ kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ci kyverno
8
```

Eight webhook configurations pointed at a Service that no longer existed. The
lab removed them by hand, and rewrote the step so that the namespace goes
before the configurations, the chart's hook is skipped, and the step fails if
anything is left. A second removal of Kyverno was then cut short, because the
API server of the lab cluster stopped answering while it ran, and every check
in it failed. The lab removed Kyverno by hand again, in the safe order. **The
rewritten Kyverno removal was not run to the end.** The order it uses ran for
Gatekeeper, as above, and not for Kyverno.

Run the block below after [break-glass](#when-the-engine-is-down-break-glass),
the next section: its steps need this Kyverno and the `policy` namespace.
Until you run it, the counts of the Gatekeeper block that name Kyverno are not
zero.

The same order was run again later on a clean runner, as step 17h of the third
recording, with the background controller on and the policies of the steps
above installed. It left nothing. These commands remove the Kyverno that this
chapter installs, in that order:

1. The policies, while the engine still runs. A rule that matches Namespaces
   or Pods is what puts those requests on Kyverno's webhooks.
2. The namespaces the commands above created (the lab names them
   `p05-07-*`), then the release without the chart's pre-delete hook.
3. The `kyverno` namespace, so that no controller is left to write the webhook
   configurations back.
4. What the release leaves: webhook configurations, CRDs and cluster roles.

```sh
kubectl delete clusterpolicy --all
kubectl delete validatingpolicy --all
kubectl delete namespace open kyverno-demo signed policy generated --ignore-not-found --wait=true
helm uninstall kyverno --namespace kyverno --no-hooks --wait --timeout 3m
kubectl delete namespace kyverno --wait=true
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found
kubectl get crd -o name | grep -E 'kyverno\.io|wgpolicyk8s\.io' | xargs -r kubectl delete --wait=true
kubectl get clusterrole,clusterrolebinding -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found
```

That recording named its own policies and namespaces. The block above and the
four counts below were run later as printed, line by line, by
[`labs/05-07-remove.sh`](../examples/security-lab/labs/05-07-remove.sh), step
17i, on Linux on a runner
([run](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51750909037),
[transcript](../examples/security-lab/evidence/05-07.txt)). It installed the
same Kyverno and made the five namespaces and four policies under this
chapter's names. Every line exited 0, and the counts went from 22, 8, 20 and 6
to zero. It was not run on macOS, whose `xargs` accepts `-r` and does not run
the command on empty input in any case.
`--all` takes every Kyverno policy in the cluster, which is right only when the
engine is going. The Kyverno [uninstall
page](https://release-1-19-0.kyverno.io/docs/installation/uninstallation/)
gives `helm uninstall` and then the webhook configurations that can stay
behind. Helm printed that it kept the `kyverno` ConfigMap because of its
resource policy, and the removal went on, because the namespace deletion took
the ConfigMap with it. In both runs the four counts at the end were all zero:

```sh
kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ci kyverno
kubectl get clusterrole,clusterrolebinding -o name | grep -ci kyverno
kubectl get namespace -o name | grep -cE 'namespace/(kyverno|kyverno-demo|open|signed|policy|generated)$'
```

<!-- gate: output -->

```
0
0
0
0
```

Those runs are of separate scripts from the one this section describes, so
that script's own removal step, F5, still has not run to the end.

### When the engine is down: break-glass

An engine is a dependency of every write it covers. The webhook configurations
are how the API server finds it: for each request they match, the API server
calls the engine's Service and waits for an answer. The `failurePolicy` decides
what happens when no answer comes. `Fail` refuses the request, and `Ignore`
lets it in. An explicit refusal from the engine is a refusal under either
value, as the Kubernetes [admission webhook
page](https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/)
says. The section on removing an engine showed configurations left behind
after the engine had gone. This section shows the engine gone while its
configurations stay, what that does to writes, and the documented way out.
The steps ran on the third recording's Kyverno, with the `ClusterPolicy`
allow-list in place.

Bring the cluster to that state first. Put the `ClusterPolicy` allow-list back
in place of the `ValidatingPolicy`, and apply `default-deny` again, which you
deleted for the Gatekeeper section. A rule that matches Namespaces is what puts
them on Kyverno's webhooks:

```sh
kubectl delete validatingpolicy allowed-registries-cel --ignore-not-found
kubectl apply -f policy-allowed-registries.yaml -f policy-default-deny.yaml
kubectl wait --for=condition=Ready clusterpolicy/allowed-registries clusterpolicy/default-deny --timeout=120s
```

Kyverno installs eight webhook configurations. The recording listed them right
after the install:

```sh
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep kyverno | sort
```

<!-- gate: output -->

```
mutatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-policy-mutating-webhook-cfg
mutatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-mutating-webhook-cfg
mutatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-verify-mutating-webhook-cfg
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-cel-exception-validating-webhook-cfg
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-exception-validating-webhook-cfg
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-global-context-validating-webhook-cfg
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-policy-validating-webhook-cfg
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-validating-webhook-cfg
```

Two of them carry the rules that match the workloads you apply:
`kyverno-resource-validating-webhook-cfg` and
`kyverno-resource-mutating-webhook-cfg`. The lab reads both before anything is
wrong. Each webhook has `failurePolicy=Fail` and a `timeoutSeconds` of 10:

```sh
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" failurePolicy="}{.failurePolicy}{" timeoutSeconds="}{.timeoutSeconds}{"\n"}{end}'
kubectl get mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" failurePolicy="}{.failurePolicy}{" timeoutSeconds="}{.timeoutSeconds}{"\n"}{end}'
```

<!-- gate: output -->

```
protect-generation-labels.kyverno.svc failurePolicy=Fail timeoutSeconds=10
validate.kyverno.svc-fail failurePolicy=Fail timeoutSeconds=10
# ...
mutate.kyverno.svc-fail failurePolicy=Fail timeoutSeconds=10
```

Kyverno's default is `Fail`, as its [installation
customization](https://release-1-19-0.kyverno.io/docs/installation/customization/)
page says. The chart's default namespace selector excludes `kube-system`, and
by default it excludes the Kyverno namespace too, which the
[troubleshooting
guide](https://release-1-19-0.kyverno.io/docs/guides/troubleshooting) also
says. The lab's Pods are in neither namespace, so the webhooks match them.

Now take the engine down. The lab makes it look like an outage: the one
admission Pod is gone, the Deployment still asks for one, and nothing can start
it. This is a lab device, not a procedure, and not the way an outage happens.
The `Recreate` strategy stops the old Pod before it starts a new one, and a
node selector that no node carries keeps the new Pod Pending. The
troubleshooting guide names the real symptom instead: Kyverno Pods are not
running, and the API server times out on webhook calls. Do not run this patch
on a cluster you care about. This is a deliberate action, on the lab cluster
only:

```sh
kubectl -n kyverno patch deploy kyverno-admission-controller --type merge -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null},"template":{"spec":{"nodeSelector":{"wedge":"none"}}}}}'
kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller
```

<!-- gate: output -->

```
deployment.apps/kyverno-admission-controller patched
# ...
NAME                                            READY   STATUS    RESTARTS   AGE
kyverno-admission-controller-7d8cd48fc6-ld4w2   0/1     Pending   0          2s
```

The old Pod is gone and the new one stays Pending. The configurations are
still there, so every request they match now fails. The lab read the
validating configuration again, to show that it stayed:

```sh
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" failurePolicy="}{.failurePolicy}{" timeoutSeconds="}{.timeoutSeconds}{"\n"}{end}'
```

<!-- gate: output -->

```
protect-generation-labels.kyverno.svc failurePolicy=Fail timeoutSeconds=10
validate.kyverno.svc-fail failurePolicy=Fail timeoutSeconds=10
```

The lab then sent three writes. The first is a create of the compliant Pod
`allowed-down`, which is `allowed.yaml` under another name:

```sh
sed 's/name: allowed$/name: allowed-down/' allowed.yaml > allowed-down.yaml
kubectl apply -f allowed-down.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
# ...
apply exit=1
```

The second is a Namespace create. The manifest is complete, with the
`restricted` label the lab gives every namespace it makes:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: down
  labels:
    pod-security.kubernetes.io/enforce: restricted
```

Save it as `down-ns.yaml`.

```sh
kubectl apply -f down-ns.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
# ...
apply exit=1
```

The third is a delete of a Pod that already exists:

```sh
kubectl -n policy delete pod allowed; echo "delete exit=$?"
```

<!-- gate: output -->

```
# ...
delete exit=1
```

All three fail, and one of the failures is the compliant Pod. `Fail` refuses
a request that the engine cannot answer, whatever the request holds. The
`# ...` line in each block stands for the error, which is an `InternalError`.
The block cuts the line so that the cluster's service address stays off the
page. Each error has this shape:

```text
Error from server (InternalError): Internal error occurred: failed calling webhook "<name>": failed to call webhook: Post "<url>?timeout=10s": dial tcp <address>:443: connect: connection refused
```

The Pod create names `mutate.kyverno.svc-fail`, because mutating webhooks run
first. The Namespace create and the Pod delete name `validate.kyverno.svc-fail`.
The person at the keyboard sees an internal error and a webhook name, and no
policy message. Nothing in it says that the engine is down, or what to do.

The Kyverno troubleshooting guide covers this under "API server is blocked".
Its solution is to delete the validating and mutating webhook configurations,
and it names the two commands. It adds that Kyverno's other webhooks are for
internal operations and usually do not need deleting, which is why six of the
eight above stay. It says that when Kyverno recovers, its webhooks are
recreated from the currently installed policies, and that you should then check
your namespace exclusions. The lab ran the two commands:

```sh
kubectl delete validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg
kubectl delete mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg
```

<!-- gate: output -->

```
validatingwebhookconfiguration.admissionregistration.k8s.io "kyverno-resource-validating-webhook-cfg" deleted
# ...
mutatingwebhookconfiguration.admissionregistration.k8s.io "kyverno-resource-mutating-webhook-cfg" deleted
```

This is the cost of the recovery, and the lab shows it. The compliant Pod is
admitted, and so is the Pod that the allow-list refuses, because nothing
enforces the allow-list while the webhooks are gone. The second command is a
deliberate action:

```sh
kubectl apply -f allowed-down.yaml; echo "apply exit=$?"
kubectl apply -f refused.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
pod/allowed-down created
apply exit=0
# ...
pod/refused created
apply exit=0
```

No controller is running, so nothing recreates the configurations yet. The
count of `resource` configurations is zero:

```sh
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -c resource
```

<!-- gate: output -->

```
0
```

Record the window, and what was admitted in it, before you restore anything.
Kyverno's [operational
runbook](https://github.com/kyverno/kyverno/blob/v1.19.2/docs/operational-runbook.md)
has a section, "What to Capture for Post-Incident Review". It asks for the
webhook configurations as YAML, the controller logs from the window, the policy
reports, and a note of what was created or admitted while enforcement was off.
Then remove what got in. The lab force-deleted the two Pods it had admitted:

```sh
kubectl -n policy delete pod refused allowed-down --force --grace-period=0
```

<!-- gate: output -->

```
Warning: Immediate deletion does not wait for confirmation that the running resource has been terminated. The resource may continue to run on the cluster indefinitely.
pod "refused" force deleted from p05-07-policy namespace
pod "allowed-down" force deleted from p05-07-policy namespace
```

Now fix the cause. The lab puts back the strategy the chart had, removes the
node selector, and waits for the Deployment:

```sh
kubectl -n kyverno patch deploy kyverno-admission-controller --type merge -p '{"spec":{"strategy":{"rollingUpdate":{"maxSurge":1,"maxUnavailable":"40%"},"type":"RollingUpdate"},"template":{"spec":{"nodeSelector":null}}}}'
kubectl -n kyverno wait --for=condition=Available deploy/kyverno-admission-controller --timeout=180s
# The webhooks come back a moment later. Wait until the rule refuses again.
until kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q BK-LAB; do sleep 3; done
```

<!-- gate: output -->

```
deployment.apps/kyverno-admission-controller patched
# ...
deployment.apps/kyverno-admission-controller condition met
```

Kyverno recreated both configurations from the policies that are installed.
Nobody applied a policy to make that happen:

```sh
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" failurePolicy="}{.failurePolicy}{" timeoutSeconds="}{.timeoutSeconds}{"\n"}{end}'
kubectl get mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" failurePolicy="}{.failurePolicy}{" timeoutSeconds="}{.timeoutSeconds}{"\n"}{end}'
```

<!-- gate: output -->

```
protect-generation-labels.kyverno.svc failurePolicy=Fail timeoutSeconds=10
validate.kyverno.svc-fail failurePolicy=Fail timeoutSeconds=10
# ...
mutate.kyverno.svc-fail failurePolicy=Fail timeoutSeconds=10
```

Then the refused Pod is refused again:

```sh
kubectl apply -f refused.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
Error from server: error when creating "refused.yaml": admission webhook "validate.kyverno.svc-fail" denied the request: 

resource Pod/p05-07-policy/refused was blocked due to the following policies 

p05-07-allowed-registries:
  allowed-registries: 'validation failure: validation error: BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit. rule allowed-registries failed at path /image/'
apply exit=1
```

Enforcement is back. The cost was a window in which the allow-list did not
apply, and the output above shows what went into it: the compliant Pod, and a
Pod that the rule would have refused. The lab ran no other writer in that
window. A real window has other writers, so keep the record the runbook
describes.

#### A scale to zero is not a wedge

Scaling the admission controller to zero looks like the same outage, and on
Kyverno 1.19.2 it is not. The release removes its own webhook configurations
when it goes down. The source is `pkg/webhooks/server.go` in the v1.19.2 tree,
in `cleanup`: when the admission controller stops and `runtime.IsGoingDown()`
is true, the server deletes two leases, and deletes the validating and mutating
webhook configurations that carry Kyverno's managed-by label. `IsGoingDown()`,
in `pkg/utils/runtime/utils.go`, is true when the Deployment has a deletion
timestamp or `spec.replicas` is 0. The lab scaled the Deployment to zero. The
`resource` configurations were gone, and the Pod the policy refuses was
admitted:

```sh
kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=0
kubectl -n kyverno wait --for=delete pod -l app.kubernetes.io/component=admission-controller --timeout=180s
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -c resource
kubectl apply -f refused.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
deployment.apps/kyverno-admission-controller scaled
# ...
0
# ...
pod/refused created
apply exit=0
```

The lab deleted the admitted Pod at once, then scaled back up. Kyverno
recreated the two configurations, and the refusal came back:

```sh
kubectl -n policy delete pod refused --force --grace-period=0
kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=1
until kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q BK-LAB; do sleep 3; done
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep resource
kubectl apply -f refused.yaml; echo "apply exit=$?"
```

<!-- gate: output -->

```
# ...
pod "refused" force deleted from p05-07-policy namespace
# ...
deployment.apps/kyverno-admission-controller scaled
# ...
validatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-validating-webhook-cfg
mutatingwebhookconfiguration.admissionregistration.k8s.io/kyverno-resource-mutating-webhook-cfg
# ...
Error from server: error when creating "refused.yaml": admission webhook "validate.kyverno.svc-fail" denied the request: 

resource Pod/p05-07-policy/refused was blocked due to the following policies 

p05-07-allowed-registries:
  allowed-registries: 'validation failure: validation error: BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit. rule allowed-registries failed at path /image/'
apply exit=1
```

The two results differ for one reason. A Pending Pod leaves the configurations
in place, so each call fails and `Fail` refuses. A Deployment at zero replicas
makes Kyverno delete the configurations, so nothing calls the engine and
nothing refuses. A scale to zero therefore opens admission, and it does so with
no record of what was admitted.

Kyverno's runbook for v1.19.2 says something else. In its section on scaling
to zero it says that with `failurePolicy: Fail`, the API server will "reject
all resource requests in scope", and it tells the operator to set `Ignore`
first. The lab saw the observation above on 1.19.2, not that outcome. The
observation and the source agree for that version. Read the source of the
version you run, or rehearse it, before you rely on either text.

The runbook lists five ways to limit Kyverno during an incident. Its decision
tree sends a certificate or webhook connectivity problem to the first one:

1. Set `failurePolicy` to `Ignore`, the least disruptive.
2. Disable one policy with `spec.admission: false`.
3. Exempt a namespace with the `webhooks` key of the `kyverno` ConfigMap.
4. Add a `PolicyException`.
5. Scale the admission controller to zero, the most disruptive.

The lab ran only the last one, and only on the lab cluster, so the first four
are cited, not run. It also ran the troubleshooting guide's deletion of the two
configurations, which is a sixth way and not on the runbook's list.

Gatekeeper has the opposite default. Its [failing
closed](https://open-policy-agent.github.io/gatekeeper/website/docs/failing-closed)
page says that Gatekeeper is "defaulting to using `failurePolicy: Ignore` for
admission request webhook errors", and that to fail closed you set
`failurePolicy` to `Fail` on its `ValidatingWebhookConfiguration`. It also
warns of a circular dependency once the cluster has lost its nodes, because a
request to add a Node is itself subject to admission, and says the loop "can
normally be mitigated by deleting the `ValidatingWebhookConfiguration`". The
lab did not run any of it.

Three steps lower the risk, each with its source:

- Run more than one admission replica. The chart's `admissionController`
  update strategy is `RollingUpdate` with `maxSurge` 1 and `maxUnavailable`
  40%, so a rollout does not stop the only replica first. The troubleshooting
  guide also suggests three replicas. The lab ran one replica, so losing its
  Pod was losing the engine. The [production notes](#production-notes) ask for
  at least two.
- Consider the chart's `features.excludeBootstrapResources.enabled`, whose
  default is false. Its comment says it excludes Node and
  CertificateSigningRequest objects from the `Fail` resource webhooks, to avoid
  a deadlock when the cluster restarts with no Kyverno Pods running. The lab did
  not turn it on.
- Rehearse this on a lab cluster before you need it. The recording did, and it
  put the engine back at the end.

### Shift left: the same rules in CI

Admission refuses an object after it has been sent. A pipeline can refuse it
before anything is sent, which is faster and easier to read. The Bookstore's
policy is written once, in Rego, under
[`examples/bookstore/policy/`](../examples/bookstore/policy/kubernetes/baseline.rego):

- `kubernetes/baseline.rego` checks Pods, workloads and Services against the
  baseline from [01.01](../01-core-workloads/01-pods.md#baseline), with a rule
  ID on every message: `BK-POL-001` for privileged, through `BK-POL-011` for a
  namespace that is not `restricted`. A namespace below `restricted` passes
  only with the two exception annotations that
  [05.09](09-running-security-on-a-platform-team.md) describes.
- `terraform/namespaces.rego` checks the namespaces a Terraform plan creates or
  changes. The rule is `BK-TF-001`: the namespace must enforce `restricted`.

The rules have unit tests. Each test changes one field of a good input and
checks that the matching rule, and only that one, fires:

```sh
opa test examples/bookstore/policy -v | tail -n 1
```

<!-- gate: output -->

```
PASS: 24/24
```

Conftest runs the same rules on files. It checks the rendered production
overlay of the Bookstore, which is what the cluster would receive, and it
checks the Terraform plan of the namespaces, read as JSON:

```sh
kubectl kustomize examples/bookstore/kustomize/overlays/prod > prod-overlay.yaml
conftest test --policy examples/bookstore/policy --all-namespaces prod-overlay.yaml
conftest test --policy examples/bookstore/policy --all-namespaces examples/bookstore/policy/terraform/plan.json
```

<!-- gate: output -->

```
672 tests, 672 passed, 0 warnings, 0 failures, 0 exceptions
# ...
14 tests, 14 passed, 0 warnings, 0 failures, 0 exceptions
```

Both pass. A rule that passes everything proves nothing, so the lab also
plants a failure: it sets the namespace's enforce label to `privileged` in a
copy of the plan and runs Conftest on that.

```sh
jq '(.resource_changes[0].change.after.metadata[0].labels["pod-security.kubernetes.io/enforce"]) = "privileged"' examples/bookstore/policy/terraform/plan.json > planted-plan.json
conftest test --policy examples/bookstore/policy --all-namespaces planted-plan.json; echo "planted plan exit=$?"
```

<!-- gate: output -->

```
FAIL - planted-plan.json - bookstore.terraform - BK-TF-001 kubernetes_namespace_v1.bookstore enforces "privileged", not restricted
14 tests, 13 passed, 0 warnings, 1 failure, 0 exceptions
planted plan exit=1
```

The plan is captured from a real `terraform plan` with the Kubernetes provider,
which is the only provider in the file. It needs no cloud account, because the
provider reads the kubeconfig it is given. The provider version is pinned in
`main.tf`, and its checksums are in the lock file beside it:

```sh
terraform init
terraform plan -out=tfplan
terraform show -json tfplan > plan.json
```

The planted fixture is the same file with one label changed. It is also the
control in CI: the pipeline's check workflow runs Conftest on it and fails
unless `BK-TF-001` is reported. A namespace plan that runs through a cloud is
a different job, and [Part
14](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md) covers
the production shape of a Terraform pipeline.

Finally, the lab lists the policies it created, to show what the cluster would
hold:

```sh
kubectl get validatingadmissionpolicy,mutatingadmissionpolicy -o name | grep p05-07 | sort
```

<!-- gate: output -->

```
mutatingadmissionpolicy.admissionregistration.k8s.io/p05-07-default-automount-off
mutatingadmissionpolicy.admissionregistration.k8s.io/p05-07-default-seccomp
validatingadmissionpolicy.admissionregistration.k8s.io/p05-07-digest-pinned
validatingadmissionpolicy.admissionregistration.k8s.io/p05-07-no-external-ips
```

### What CI runs, and what it does not

The Bookstore pipeline has a `policy` job. It runs the unit tests, Conftest on
the rendered overlay, and Conftest on the Terraform plan, and `sign` waits for
it like every other gate. Each step calls `ci/scan.sh`, which runs the tool
from a digest-pinned image, the same way the other scanners do. The check
workflow gives the job a control, so that a Conftest that stops reporting the
planted namespace fails the build.

The scanner commands ran on a Linux Docker host while this chapter was written.
The job itself has not run on GitHub Actions, so it is read, not run, until a
pipeline run on the repository shows it.

### Cited, not run

The items below belong to the Kyverno, break-glass and choosing sections, and
the lab did not run them. Each names the source the chapter relies on, and the
chapter shows no output for it.

- **`generateExisting`.** The lab showed that a Namespace created before the
  policy got no NetworkPolicy, and did not set the field that changes it. See
  the Kyverno [generate
  page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/generate/).
- **A generated object that is edited.** The lab deleted the NetworkPolicy and
  did not change it. The generate page says that with `synchronize: true` a
  change to the generated object may be reverted.
- **Permissions for other generated kinds.** Only NetworkPolicy was generated.
  The generate page says that other kinds may need extra permissions for the
  background controller.
- **`Audit` for the allow-list, and a Deployment's Pods.** The allow-list ran in
  `Enforce`, on bare Pods. See the [validate
  page](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/validate/)
  for the two actions.
- **The runbook's other four options.** Setting `failurePolicy` to `Ignore`,
  disabling one policy, exempting a namespace and a `PolicyException` are in
  Kyverno's [operational
  runbook](https://github.com/kyverno/kyverno/blob/v1.19.2/docs/operational-runbook.md).
  The lab ran only the scale to zero.
- **A wedge that Kyverno causes itself, and the chart's
  `excludeBootstrapResources`.** The lab used a node selector to remove the
  engine. It did not restart a cluster with no Kyverno Pods, and it did not turn
  on the chart option. See the chart's `values.yaml` in chart 3.9.2.
- **Kyverno 1.20.** The lab pinned chart 3.9.2, which is Kyverno 1.19.2. The
  overview page says `ClusterPolicy` will be removed in 1.20. See the [1.20.0
  release](https://github.com/kyverno/kyverno/releases/tag/v1.20.0) and the
  [migration guide](https://release-1-19-0.kyverno.io/docs/guides/migration-to-cel/).
- **Gatekeeper's `Fail` setting and its deadlock advice.** Only the validate
  rule ran. See Gatekeeper's [failing
  closed](https://open-policy-agent.github.io/gatekeeper/website/docs/failing-closed)
  page.
- **The parts of the choosing table the lab did not exercise.** That is
  Gatekeeper mutation and its CEL engine, and the "stable since" versions. See
  the sources under the table.

## How it works under the hood

- **CEL runs in the API server.** A `ValidatingAdmissionPolicy` is compiled when
  it is created and evaluated for each matching request, with a cost limit so a
  slow expression cannot stall the server. There is no call out to a webhook.
  `object` is the new object, `oldObject` the stored one on an update, and
  `params` the value a binding supplies.
- **A mutation is a merge.** An apply configuration is merged with server-side
  apply, so it sets the fields it names and leaves the rest. The upstream page
  warns that an apply configuration may not change atomic structs, maps or
  arrays, because values it does not name can be lost. The policies here set
  single fields for that reason, and they leave a whole list or map alone.
- **A volume is not a field.** The lab's automount policy set
  `automountServiceAccountToken` to `false`, and the Pod still had its
  `kube-api-access` volume, so the token stayed mounted. The volume is a
  separate part of the Pod, and a mutation that changes one field does not
  remove another part. The lab did not trace which admission plugin added the
  volume, so it cites the observed result, not the cause.
- **Matching is by namespace label here.** The bindings select namespaces with a
  label. Labelling a namespace applies the policies to what is created in it
  afterwards, and nothing already running is changed. A rollout that wants the
  running workloads checked uses Audit, which reports them.
- **Kyverno is a webhook.** Its admission controller answers each request, and
  `failurePolicy` decides what a timeout does. `verifyImages` contacts the
  registry for the digest and the signature, and the Sigstore services for the
  log entry, from inside the admission controller's Pod. Those lookups run
  while the API server waits, so a slow resolver or a slow registry becomes a
  refused Pod once the webhook's 30 seconds are used, as the lab saw.
- **Gatekeeper audits what exists.** Its audit controller lists the objects
  the constraint matches on an interval, and writes the violations into the
  constraint's status. A `dryrun` constraint denies nothing at admission, and
  the audit still reports.
- **Rego and CEL solve different problems.** CEL is small and fast and runs in
  the server. Rego is a full logic language, which is why it can reason about
  a whole plan or a list of containers with nested conditions, and why it runs
  in a webhook or in CI.

## Production notes

> **In production:** start every new rule in `Audit`, or `warn` for the built-in
> pair, and read the report for a release before switching to `Enforce`. The
> privileged rule above shows the shape of that report.

> **In production:** a webhook policy engine is a dependency of every write in
> the cluster. Run it with at least two replicas, set `failurePolicy` on
> purpose, and exclude the system namespaces from its own rules. Operating a
> cluster that runs it is taught in [Part
> 10](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) and
> [Part
> 14](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md).

> **In production:** a rule that must have an exception gets one, with a
> reason and an expiry, as the exception record in
> [05.09](09-running-security-on-a-platform-team.md), two annotations on the
> Namespace, not as a dropped match. Kyverno's `PolicyException` and a
> binding's label selector are both ways to make an exception; both should be
> reviewed as code.

> **In production:** verify identity, not only a signature. A key proves that
> someone holding it signed the image. A keyless identity proves which
> workflow built it. The [07.03](../07-delivery/03-cicd-pipeline.md) chapter
> signs that way, and the rule here checks the same identity, branch included.

> **In production:** remove a policy engine in an order that leaves no webhook
> behind. Delete the policies, then the engine's namespace, so that its
> controllers stop, and only then the webhook configurations, the CRDs and the
> cluster roles. A controller that is still running writes its webhook
> configurations back, and a configuration that outlives its Service makes the
> requests it matches fail or wait. Count what is left, and check that the
> count came from a `kubectl` call that succeeded.

> **In production:** a webhook engine adds load to the API server. In this lab
> the control plane Pods restarted during installs, on a cluster that was short
> of CPU and disk, and the lab does not know how much of that the engines
> caused. Size the control plane for the engine, install it at a quiet time, and
> watch the restart count of the control plane Pods while you do.

> **In production:** write the break-glass path down before you need it. Set
> `failurePolicy` on purpose for each policy, name the two resource webhook
> configurations and who may delete them, and say what to capture before a
> deletion. Rehearse the path on a lab cluster, and alert on the webhook's
> availability and on the configurations being absent. The [troubleshooting
> guide](https://release-1-19-0.kyverno.io/docs/guides/troubleshooting) and
> the [operational
> runbook](https://github.com/kyverno/kyverno/blob/v1.19.2/docs/operational-runbook.md)
> are the sources for the steps. The cluster side of running a webhook engine
> is in [Part
> 10](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) and
> in [11.01](../11-advanced-production-patterns/01-admission-webhooks.md).

## Quick Reference

```yaml
# ValidatingAdmissionPolicy: refuse what the expression rejects
spec:
  failurePolicy: Fail
  validations:
    - expression: "object.spec.containers.all(c, c.image.contains('@sha256:'))"
      reason: Forbidden
---
# Binding: where the policy applies, and what happens on a failure
spec:
  policyName: <policy>
  validationActions: [Deny]        # or [Audit], [Warn]
  matchResources:
    namespaceSelector:
      matchLabels:
        lab-policies: "true"
```

```yaml
# MutatingAdmissionPolicy: a default, only when the field is unset
spec:
  matchConditions:
    - name: seccomp-unset
      expression: "!has(object.spec.securityContext) || !has(object.spec.securityContext.seccompProfile)"
  mutations:
    - patchType: ApplyConfiguration
      applyConfiguration:
        expression: "Object{spec: Object.spec{securityContext: Object.spec.securityContext{seccompProfile: Object.spec.securityContext.seccompProfile{type: \"RuntimeDefault\"}}}}"
```

```yaml
# The token: set it in the manifest. A policy that changes the field does not
# remove a volume the Pod already has.
spec:
  automountServiceAccountToken: false
```

```yaml
# Kyverno: report first, then refuse
spec:
  rules:
    - name: <rule>
      validate:
        failureAction: Audit   # then Enforce
    - name: <image rule>
      verifyImages:
        - imageReferences: ["<registry>/*"]
          type: SigstoreBundle   # match the type to how the pipeline signs
          verifyDigest: true
          required: true
          failureAction: Audit   # then Enforce
          attestors:
            - entries:
                - keyless:
                    issuer: "https://token.actions.githubusercontent.com"
                    subject: "<the workflow identity, branch included>"
                    rekor:
                      url: https://rekor.sigstore.dev
```

```yaml
# Allow-list: admit images from the named registries only
spec:
  rules:
    - name: allowed-registries
      validate:
        failureAction: Enforce
        foreach:
          - list: "request.object.spec.containers"
            pattern:
              image: "<registry>/* | <registry>/*"
```

```yaml
# Mutate: a default label, added only when the author left it out
spec:
  rules:
    - name: add-default-label
      mutate:
        patchStrategicMerge:
          metadata:
            labels:
              +(data-classification): internal
```

```yaml
# Generate: a default-deny NetworkPolicy in each new namespace
spec:
  rules:
    - name: default-deny
      match:
        any:
          - resources:
              kinds: ["Namespace"]
      exclude:
        any:
          - resources:
              namespaces: ["kube-system", "default", "kyverno"]
      generate:
        apiVersion: networking.k8s.io/v1
        kind: NetworkPolicy
        name: default-deny
        namespace: "{{request.object.metadata.name}}"
        synchronize: true
        data:
          spec:
            podSelector: {}
            policyTypes: ["Ingress", "Egress"]
```

```sh
# Break-glass: the engine is down and its webhooks block writes.
# Record the window and what was admitted, then restore.
kubectl delete validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg
kubectl delete mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg
# Once the engine is back, both configurations should return:
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep resource
```

```sh
# Shift left: the same rules, before anything is applied
opa test <policy-dir> -v
conftest test --policy <policy-dir> --all-namespaces <rendered.yaml>
```

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **A Pod in a namespace labelled for the policies sets
   `automountServiceAccountToken: true` and names a ServiceAccount called
   `catalog`. The `MutatingAdmissionPolicy` for the token is bound to the
   namespace. Does the Pod keep the token mounted, and which field decides it?**
    <details><summary>Show answer</summary>

    Yes, it keeps the token. The policy's `matchConditions` only fire when the
    field is absent, and here it is set to `true`, so the mutation never runs.
    The field that decides it is the Pod's own `automountServiceAccountToken`.
    A dedicated ServiceAccount makes `true` acceptable under the baseline, and
    the Rego rule `BK-POL-008` checks that. Even when the field is absent, the
    lab showed that the policy's change does not remove the token volume, so
    the manifest is the control.

    </details>

2. **A tag moves to a new image after review. Which control in this chapter
   refuses the Pod, and does it check who built the image? Which control
   would?**
    <details><summary>Show answer</summary>

    The digest rule, `digest-pinned`, refuses a Pod whose image has no
    digest, so a moving tag is refused at admission. It does not check who built
    the image, because a digest names bytes and says nothing about their author.
    The Kyverno `verifyImages` rule checks the signature, and so checks that the
    key or identity it names signed those bytes. The lab ran that rule: it
    admitted the pipeline's digest and refused an image with no signature.

    </details>

3. **Security question: an attacker pushes an image with a valid digest and no
   signature to a registry the Bookstore's Pods may pull from. Which admission
   control stops it, which does not, and why does the digest rule not stop it?**
    <details><summary>Show answer</summary>

    The digest rule does not stop it, because the image has a digest, and the
    rule only checks that one is present. `verifyImages` with `required: true`
    stops it in a namespace the rule covers, because the image has no signature
    from the named key. The mutating defaults do not stop it either: they set
    fields on a Pod, and they do not look at the image. The gap is that a rule
    covers only the namespaces it selects, so a namespace left out of the rule
    is open to this attack.

    </details>

4. **Why is a rule that is `Audit` in Kyverno and `dryrun` in Gatekeeper not yet
   a control?**
    <details><summary>Show answer</summary>

    Neither refuses anything. Each records the violation and lets the object
    in, so the rule describes what the cluster would do, not what it does. The
    rule becomes a control when it is in `Enforce`, or when CI refuses the
    manifest before it is applied, and the report has been read and the
    findings fixed or excepted.

    </details>

5. **An engine's Pod is Pending and its `failurePolicy` is `Fail`. What does a
   Pod create return, why is the compliant Pod refused too, and what is the
   documented first step?**
    <details><summary>Show answer</summary>

    The create returns an `InternalError` that names the webhook and ends in
    `connection refused`. The compliant Pod is refused too, because `Fail`
    refuses any request the engine cannot answer, and a Pending Pod answers
    nothing. The documented first step is to delete the two resource webhook
    configurations, as the troubleshooting guide's "API server is blocked"
    section says. The lab ran that step, and then saw the refused Pod admitted
    until the engine came back, so the next step is to record what was
    admitted in that window.

    </details>

6. **Why did scaling Kyverno to zero admit the refused Pod, when a Pending Pod
   refused it?**
    <details><summary>Show answer</summary>

    At zero replicas `IsGoingDown()` is true, and the admission controller's
    cleanup deletes the resource webhook configurations. With no configuration,
    nothing calls the engine, so nothing refuses the Pod. A Pending Pod leaves
    the configurations in place, so the calls fail, and `Fail` refuses. The
    lab showed both results on one version, and Kyverno's runbook describes the
    scale to zero differently, so read the source of the version you run.

    </details>

7. **Security question: the allow-list admits `registry.k8s.io/*`. A
   compromised image is pushed to a path under that registry. Does the rule
   stop it, and which control in this chapter would?**
    <details><summary>Show answer</summary>

    The rule does not stop it. The image string starts with `registry.k8s.io/`,
    so the allow-list admits it, as it admitted the pause image. The digest rule
    does not stop it either, because a newly pushed image has a digest. The
    `verifyImages` rule would, in a namespace it covers: it checks the signature
    and the identity that signed the bytes, so an image without a signature from
    the named workflow is refused. An allow-list narrows where images come from,
    and does not show who built them.

    </details>

8. **A Namespace was created last month. Does the default-deny generate rule
   give it a NetworkPolicy? What would?**
    <details><summary>Show answer</summary>

    No. The lab showed that a Namespace created before the policy got no
    NetworkPolicy. The setting that changes this is `generateExisting`, inside
    the rule's `generate` block, which the generate page describes. The lab did
    not run it, so test it on a lab cluster before you rely on it. Until then,
    apply the NetworkPolicy to the old Namespace by hand.

    </details>

## Further reading

- [Admission
  controllers](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/)
  and the two phases of admission.
- [Validating admission
  policy](https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/)
  and [mutating admission
  policy](https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/).
- [Pod Security
  Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/),
  the built-in levels from chapter 02.
- [Kyverno documentation](https://kyverno.io/docs/) and [Gatekeeper
  documentation](https://open-policy-agent.github.io/gatekeeper/website/docs/).
- [OPA policy testing](https://www.openpolicyagent.org/docs/policy-testing)
  and [Conftest](https://www.conftest.dev/).
- [cosign verify](https://docs.sigstore.dev/cosign/verifying/verify/) for the
  signature checks in this chapter.
- [05.03](03-supply-chain.md) for the signing and digests this chapter relies
  on, and [11.01](../11-advanced-production-patterns/01-admission-webhooks.md)
  for writing a webhook.
- [Kyverno
  troubleshooting](https://release-1-19-0.kyverno.io/docs/guides/troubleshooting),
  including the "API server is blocked" section used in the break-glass steps.
- [Kyverno operational runbook
  (v1.19.2)](https://github.com/kyverno/kyverno/blob/v1.19.2/docs/operational-runbook.md)
  and its five options for limiting Kyverno during an incident.
- Kyverno
  [mutate](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/mutate/)
  and
  [generate](https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/generate/)
  pages.
- [Kyverno CEL migration
  guide](https://release-1-19-0.kyverno.io/docs/guides/migration-to-cel/),
  for moving a `ClusterPolicy` to a `ValidatingPolicy`.
- [Gatekeeper: failing
  closed](https://open-policy-agent.github.io/gatekeeper/website/docs/failing-closed).
- [Admission
  webhooks](https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/),
  for the `failurePolicy` values and their timeouts.
