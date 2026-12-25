# GKE operations for engineers who know EKS

> GKE is EKS with the line between you and the provider moved. Autopilot takes
> the nodes, Dataplane V2 runs Cilium, Gateway API becomes a Google load
> balancer, and the upgrade calendar lives in a policy. This chapter maps what
> you already know from EKS onto those four changes, and says plainly which
> parts ran and which parts are only cited.

**Estimated time:** ~50 min read · ~15 min hands-on (the offline lab runs
about 2.5 minutes on a runner)

**Tier:** A. Part A of the lab needs no cluster. Part B makes its own kind
cluster. Run it only on a machine whose Docker engine you own.

**Prerequisites:** [10.01] managed model · [10.03] Workload Identity ·
[10.04] networking · [10.07] `terraform test` with a mock provider ·
[05.02] Pod Security · [05.07] admission and ValidatingAdmissionPolicy ·
[02.05] Gateway API · [02.06] network policies · [14.02] EKS lifecycle ·
the [Part 16 README][p16]

**You'll know after this:**

- map each of the 17 Part 16 rows to its EKS counterpart, and say which
  rows are run, run offline, cited or still waiting
- say what Autopilot refuses, what it bills and what it manages, and write
  the approximating ValidatingAdmissionPolicy that the lab uses, saying what
  it cannot check
- set a release channel, a maintenance window and an exclusion, and say why
  the default version of a new cluster is not always the newest one
- compare the GKE Gateway policy objects with the Gateway API you already
  run, and say which part is portable
- read a network policy log record beside a Hubble verdict and say what each
  one records
- price logging, monitoring and Cloud NAT from the published rates
- set Backup for GKE beside Velero and Binary Authorization beside Kyverno,
  from Google's documentation, and say what neither comparison can settle
  without a cluster
- run `terraform test` against a mock `google` provider, and say what a
  passing run does not prove

<!-- tags: gke, autopilot, release-channels, maintenance-windows, gateway-api, dataplane-v2, cilium, hubble, backup-for-gke, binary-authorization, terraform-test, cloud-nat, validating-admission-policy, trivy -->

## Why this exists

This chapter is taught from Google's documentation, with offline labs. No GKE
cluster was used for it, so no step here carries the "Run on GKE" marker.
Where a real GKE cluster did run a step, the guide says so and links the step.
Those are the L1 run on 2026-09-03, recorded in
[examples/gke/README.md][l1], and the steps run on 1.37.1-gke.1552000 on
2026-11-04: [10.02] (lines 54 and 193), [10.03] (lines 60 and 378),
[10.04] (lines 497, 541 and 564), [10.05] (lines 237 to 634) and [10.06]
(line 493). Line 381 of 10.03 says "Autopilot was not tested". This chapter
does not test it either. It approximates five Autopilot rules on kind and
labels the result as an approximation.

Part 14 covers EKS in depth. Part 16 covers GKE the same way, but it is parked
under its own rule: no chapter in it is written as finished until its lab has
run on a real cluster. Until then, this chapter gives an EKS engineer the
bridge. It says what carries over, what changes, and what is still open.

### What this chapter ran and what it only cites

The lab for this chapter ran offline, on a CI runner. Part A needs no cluster.
Part B ran against a one-node kind cluster, with Cilium 1.20.6 in place of
GKE's managed Dataplane V2 and the Gateway API v1.6.3 bundle. The recording is
the seventh run of the script:

- 26 checks ran, with 0 failed.
- `terraform test` ran nine times against the mock provider. With a planted
  regression, eight passed and one failed.
- Trivy 0.76.1 reported five findings on the root, and four with
  `private_nodes = true`. The root has changed since. A later, shorter run
  ([after step 7](#after-step-7-four-of-the-findings-fixed)) scans both
  versions.
- The `cilium` GatewayClass was Accepted, and Hubble showed a denied client
  as DROPPED and an allowed client as FORWARDED.

The lab script is [labs/10-11.sh][lab]. Every other GKE fact in this chapter
is cited to Google's documentation. The pages were read on 2026-12-21. Each
citation gives the page's own "Last updated" date where the page shows one.
Pricing pages show no date, so their numbers are the ones on the page on that
day. Check them before you rely on a figure.

### Part 16's 17 rows and where each is covered

Part 16 maps 17 topics to their GKE equivalents. The table gives the EKS
counterpart from Part 14, where the topic is covered now, and its
status. The statuses mean:

- **Run on GKE**: a real GKE cluster ran the step.
- **Run offline**: the offline lab ran it, on kind or with `terraform test`.
- **Cited**: the claim rests on Google's documentation and was not run here.
- **Waiting**: the topic waits for its Part 16 lab to run on a real cluster.

| Part 16 row | EKS counterpart (Part 14) | Covered now in | Status |
|---|---|---|---|
| 01 Terraform state on GCS | [14.01] | [14.01] generic, [10.02] | Waiting: the GCS backend is not covered |
| 02 Cluster lifecycle and release channels | [14.02] | This chapter, [release channels](#release-channels-maintenance-windows-and-node-upgrades); [10.01]; [19.07]; [08.01]; L1 | Cited |
| 03 Autopilot vs Standard | none | This chapter, [Autopilot against Standard](#autopilot-against-standard) | Run offline in part (the approximation); Autopilot cited |
| 04 Workload Identity | [14.03] (in part) | [10.03] (its section 2c) | Run on GKE in part |
| 05 Storage: PD CSI | [14.04] | [10.05] | Run on GKE |
| 06 Logging and Monitoring cost | [14.05] | This chapter, [logging and monitoring cost](#logging-and-monitoring-cost) | Cited |
| 07 Cost guardrails | [14.06] | [10.06] (line 493, a node pool bound, run on GKE); `budget.tf` under `terraform test` | Run on GKE in part; the budget config is tested offline |
| 08 Infrastructure CI/CD and drift | [14.07] | [10.07], [14.07] | Waiting: same shape, GCS backend |
| 09 Private clusters, Cloud NAT, egress | [14.08] | This chapter, [private nodes and Cloud NAT](#private-nodes-and-cloud-nat); `nat.tf` under `terraform test`, [step 3](#step-3-nine-runs) | Cited; the config is tested offline |
| 10 Dataplane V2 | [14.15] (in part) | [10.04] (observed on GKE), this chapter, [policy logging beside Hubble](#dataplane-v2-policy-logging-beside-hubble) | Cited; Hubble run offline |
| 11 Arm nodes | [14.09] | none | Waiting |
| 12 GitOps bootstrap | [14.10] | [14.10], Part 07 | Waiting |
| 13 Supply chain, Binary Authorization | [14.12] | This chapter, [Binary Authorization](#binary-authorization-against-kyverno); [05.03]; [05.07]; [15.03] | Cited |
| 14 Gateway API on GKE | none | This chapter, [Gateway policy](#gkes-gateway-policy-objects-against-envoy-gateway); [10.04]; [02.05]; [02.08] | Cited; the portable half runs on Cilium |
| 15 Backup for GKE vs Velero | [14.14] | This chapter, [Backup for GKE](#backup-for-gke-against-velero); [08.06] | Cited |
| 16 Security posture and runtime | [14.13] | [05.08]; [14.13] | Waiting |
| 17 Multi-cluster and DR | [14.11], [14.17] | [11.06] | Waiting |

Rows 03 and 14 have no counterpart in Part 14, so the EKS column is empty for
them.

## Mental model

Four things change when you move an EKS habit to GKE. Each one changes who
owns a piece of the system.

- **The owner line moves.** On GKE Autopilot, Google owns the nodes. It
  manages node upgrades and repairs, bin-packing and vertical Pod
  autoscaling, and it applies a preset security configuration. You still own
  the workloads, their RBAC, their images and their namespaces. On GKE
  Standard you own the node pools. Autopilot is the mode that moves the line
  furthest, so the security questions move with it. Which privileges a Pod
  may ask for is now set by Google's admission rules, not by your node
  configuration.
- **The dataplane is Cilium.** Dataplane V2 is GKE's eBPF dataplane, built on
  Cilium. Its agent is the `anetd` DaemonSet in `kube-system`, and it is the
  default for new Autopilot clusters. Network policy logging is built in, so
  an allow or deny decision can be read back as a log record. Part 14 covers
  Cilium on EKS in [14.15].
- **Gateway API is a Google load balancer.** A GKE GatewayClass such as
  `gke-l7-global-external-managed` creates a Google Cloud load balancer. The
  route objects you write are standard Gateway API. The policy objects
  attached to Gateways, Services and ServiceImports are not. Those are
  `GCPGatewayPolicy`, `GCPBackendPolicy` and `HealthCheckPolicy`, and they
  live in `networking.gke.io/v1`.
- **The upgrade calendar lives in policy.** On GKE a release channel decides
  which versions a cluster is offered and when they become upgrade targets, a
  maintenance window decides when upgrades may run, and an exclusion decides
  what is held back. Those three settings are the calendar. [14.02] is the
  EKS lifecycle to set beside them.

Read the four points as a single change. You still run the same Kubernetes
objects. Google now makes more of the decisions about the nodes, the load
balancer and the calendar, so your job is to read the policy that makes them
and to check it.

## Threats and controls

The threats below belong to running GKE, not to one container. Each one is a
way the system can be less safe than its manifests say. Only threats specific
to this subject are listed here.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A privileged or host-namespace workload is admitted | Autopilot refuses privileged containers and host namespaces by default. It does not enforce non-root or privilege-escalation prevention, so the baseline still applies. The lab approximates five of its rules in a ValidatingAdmissionPolicy and labels that as an approximation | [05.02]; [the approximation](#an-approximation-on-kind-and-what-it-cannot-check) |
| A node service account holds project-wide rights | A dedicated node service account, with its own IAM members, defined in the root and checked by `terraform test` | [10.03]; [10.07] |
| The control plane or nodes are reachable from the internet | Authorized networks that leave out Google Cloud public addresses, which a `terraform test` run asserts, and private nodes, switched on with the root's `private_nodes` variable. A private node gets no external IP, and Cloud NAT gives it outbound access. The recorded Trivy run reports four findings with it on, against five without, and [the root has since fixed four](#after-step-7-four-of-the-findings-fixed) | [10.04]; [private nodes and Cloud NAT](#private-nodes-and-cloud-nat) |
| A forced upgrade removes an API that a workload still uses | A release channel, a recurring maintenance window, and exclusions with a "No minor upgrades" or "No minor or node upgrades" scope. Most control plane repairs and Compute Engine maintenance ignore these settings | [14.02]; [19.07]; [channels and exclusions](#release-channels-maintenance-windows-and-node-upgrades) |
| An unsigned or unreviewed image is deployed | Binary Authorization with an attestation requirement, tried first in dry-run mode. Break-glass use is logged in Cloud Audit Logs. Cited, not run here | [05.03]; [05.07]; [15.03]; [Binary Authorization](#binary-authorization-against-kyverno) |
| A policy decision that nobody can see, such as an allowed or denied flow | Network policy logging with Dataplane V2, which writes `policy-action` records to Cloud Logging. Compare them with a Hubble verdict on the same flow | [02.06]; [Hubble beside the policy log](#dataplane-v2-policy-logging-beside-hubble) |
| A restore brings back more than the job needed | Backup for GKE can restore to another cluster or project, and transformation rules change objects at restore time. Limit who may restore, and rehearse each restore before you need it | [08.06]; [14.14] |
| A green mock test read as proof | `terraform test` with a mock provider checks the logic of the plan. The lab's step 5 shows a value that only GKE can judge passing under the mock, so a passing run proves the plan's logic and nothing about GKE's acceptance | [10.07]; [step 5](#step-5-deliberate-a-value-only-gke-can-judge) |

## Diagrams

Three sketches show who owns what, what one upgrade passes through, and how
one route reaches a backend. The facts behind each arrow are in the sections
below and in the pages they cite.

### Diagram A: who owns what, Standard and Autopilot

```text
  Concern              STANDARD            AUTOPILOT
  -------------------  ------------------  ------------------
  Pod specs, RBAC      you                 you
  control plane        Google              Google
  node pools           you                 Google
  node upgrades        you, by strategy    Google, surge
  node scaling         you, per pool       Google
```

### Diagram B: one upgrade, from channel to node

```text
  release channel (Regular is the default)
     |  a patch is a target at least one week after it appears
     v
  maintenance window and exclusions: decide when it may start
     v
  control plane   (repairs and Compute Engine maintenance
     |             do not respect these policies)
     v
  node pool, surge: maxSurge 1, maxUnavailable 0 by default
     v
  Pods move to the replacement nodes
```

### Diagram C: one HTTPRoute, two gateways

```text
  GKE (cited)                         lab (kind, Cilium)
  GatewayClass                        GatewayClass
  gke-l7-regional-external-managed    cilium
        |                                   |
  Gateway "shop"                      Gateway "shop"
        |                                   |
  HTTPRoute "shop"                    HTTPRoute "shop"
  (same rules)                        (same rules)
        |                                   |
  Service "catalog" or "ui"           Service "catalog" or "ui"
```

The GatewayClass picks the implementation behind each Gateway. The GKE side
is cited from Google's pages. The lab side ran on kind.

## Autopilot against Standard

Autopilot and Standard are two GKE modes. Autopilot hands the node layer to
Google. Standard leaves it with you. This chapter created no GKE cluster, so
every GKE claim below is cited, not observed. Fargate and Karpenter take
another route to node capacity. See
[Part 10 ch.06](06-node-autoscaling-cost-multicloud.md) for both.

### What Autopilot manages

The [Autopilot overview][ov] (page dated 2026-12-18) says Google manages
nodes, scaling, security and preset configuration. Node upgrades and repairs,
bin-packing and vertical Pod autoscaling are handled for you. In practice:

- You do not manage node pools. Google runs the nodes.
- Autopilot upgrades nodes with surge. Standard offers surge (the default),
  blue-green and autoscaled blue-green (Preview). See [strategies][strat]
  (dated 2026-12-16) and the [node upgrade
  section](#surge-and-blue-green-node-upgrades).
- Every Pod gets RuntimeDefault seccomp, and Workload Identity Federation for
  GKE is enabled. See [security][sec] (dated 2026-12-16).

Google's presets do not replace the baseline. The security page says Autopilot
does not enforce non-root execution or privilege-escalation prevention, so
`runAsNonRoot` and `allowPrivilegeEscalation: false` stay yours to set. The
split between what Google runs and what you run is in
[Part 10 ch.01](01-managed-kubernetes-model.md).

### What it refuses

The [security page][sec] lists what Autopilot blocks:

- Privileged containers. Verified partners are allowed for security and
  monitoring tooling.
- Host namespaces: `hostNetwork`, `hostPID` and `hostIPC`. Some verified
  partner containers may use them.
- hostPath, except read-only under `/var/log`.
- A specific `hostPort`. Random ports from a known range can be set up by
  hand.
- Capabilities beyond the Baseline set. NET_ADMIN needs the cluster flag
  `--workload-policies=allow-net-admin`.
- Services with `spec.externalIPs` (CVE-2020-8554).
- Workloads in GKE-managed namespaces, such as `kube-system`.

Autopilot does not enforce non-root execution or privilege-escalation
prevention. The page suggests the PodSecurity admission controller in
specific namespaces for more restrictions. Your namespaces still need the
`restricted` labels from [05.02](../05-security/02-pod-security.md).

On Autopilot, mutating webhooks and ValidatingAdmissionPolicy objects also
cannot target nodes, persistentvolumes, certificatesigningrequests or
tokenreviews.

The [privileged workloads troubleshooting page][warden] documents a GKE
Warden message for privileged workloads that miss an allowlist. That is the
only refusal text Google documents here. The policy below does not print it.

### How it bills

The [pricing page][price] (no update date shown) says:

- General Autopilot workloads are billed per second on the CPU, memory and
  ephemeral storage their running Pods request, with no minimum duration.
- Autopilot sets a default request when you give none. It raises requests
  below its minimums or off its CPU-to-memory ratio. Those raised values are
  what is billed.
- Scheduled Pods in ImagePullBackOff or CrashLoopBackOff are billed.
  Unscheduled and completed Pods are not. Unmodified system DaemonSet Pods
  and OS overhead are not billed.
- Pods that select specific hardware (accelerators, machine series, some
  compute classes) are billed per node plus an Autopilot management premium.
- The cluster fee and the free-tier credit are in [10.01](01-managed-kubernetes-model.md). The credit does not apply to
  regional clusters.

These are the figures on the page on 2026-12-21. Check the page before you
budget.

### An approximation on kind, and what it cannot check

The lab cannot run Autopilot. It applies a ValidatingAdmissionPolicy (VAP) to
a kind cluster instead. The policy approximates five rules from the security
page. It is not GKE Warden, it checks fewer fields, and it runs on any cluster
with the VAP API. VAP is Stable since Kubernetes v1.30 ([docs][vap]).
Policy engines are covered in
[05.07](../05-security/07-admission-control-and-policy-as-code.md).

This is step 10 of the hands-on, shown here with its explanation. The lab
script writes the file below. It holds the namespace and the ServiceAccount as
well as the policy and its binding. The namespace is labelled
`p10-11-autopilot-rules: "on"`, which is what the binding selects, and it
carries the `restricted` Pod Security labels.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p10-11-ap
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
    p10-11-autopilot-rules: "on"
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: ap, namespace: p10-11-ap}
automountServiceAccountToken: false
---
# APPROXIMATION of five rules of Google's "Autopilot security capabilities" page.
# It is not GKE Warden: it checks fewer fields, and it runs on any cluster.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: p10-11-autopilot-approx
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["deployments", "daemonsets", "statefulsets"]
  variables:
    - name: podspec
      expression: "object.kind == 'Pod' ? object.spec : object.spec.template.spec"
    - name: ctrs
      expression: "variables.podspec.containers + (has(variables.podspec.initContainers) ? variables.podspec.initContainers : [])"
    - name: vols
      expression: "has(variables.podspec.volumes) ? variables.podspec.volumes : []"
  validations:
    - expression: "variables.ctrs.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || !c.securityContext.privileged)"
      message: "approximation of an Autopilot rule: privileged containers are not allowed"
    - expression: "!(has(variables.podspec.hostNetwork) && variables.podspec.hostNetwork) && !(has(variables.podspec.hostPID) && variables.podspec.hostPID) && !(has(variables.podspec.hostIPC) && variables.podspec.hostIPC)"
      message: "approximation of an Autopilot rule: host namespaces are not allowed"
    - expression: "variables.ctrs.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort) || p.hostPort == 0))"
      message: "approximation of an Autopilot rule: hostPort is not allowed"
    - expression: "variables.vols.all(v, !has(v.hostPath) || v.hostPath.path.startsWith('/var/log')) && variables.ctrs.all(c, !has(c.volumeMounts) || c.volumeMounts.all(m, !variables.vols.exists(v, v.name == m.name && has(v.hostPath)) || (has(m.readOnly) && m.readOnly)))"
      message: "approximation of an Autopilot rule: hostPath only under /var/log, mounted read-only"
    - expression: "variables.ctrs.all(c, !has(c.securityContext) || !has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || !c.securityContext.capabilities.add.exists(x, x == 'NET_ADMIN' || x == 'ALL'))"
      message: "approximation of an Autopilot rule: NET_ADMIN is not allowed"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: p10-11-autopilot-approx
spec:
  policyName: p10-11-autopilot-approx
  validationActions: ["Deny"]
  matchResources:
    namespaceSelector:
      matchLabels:
        p10-11-autopilot-rules: "on"
```

Apply it, then check that the expressions type-check:

```bash
kubectl apply -f ap-policy.yaml
sleep 8
kubectl get validatingadmissionpolicy p10-11-autopilot-approx -o jsonpath='type-check warnings: {.status.typeChecking.expressionWarnings}{"\n"}'
```

<!-- gate: output -->

```text
namespace/p10-11-ap created
serviceaccount/ap created
validatingadmissionpolicy.admissionregistration.k8s.io/p10-11-autopilot-approx created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p10-11-autopilot-approx created
type-check warnings: 
```

No type-check warnings means the expressions compile. It does not mean they
match Autopilot.

Each case below changes one part of a Deployment in namespace `p10-11-ap`.
The lab's helper `ap_deploy` prints the Deployment with the changed lines
spliced in, and every case is a server-side dry run, so no Pod starts and the
checks need no CNI. The conforming Deployment is this one, and it carries the
baseline from [01.01](../01-core-workloads/01-pods.md):

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: ok, namespace: p10-11-ap}
spec:
  replicas: 1
  selector: {matchLabels: {app: ok}}
  template:
    metadata: {labels: {app: ok}}
    spec:
      serviceAccountName: ap
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
          args: ["netexec", "--http-port=8080", "--udp-port=-1"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

The refused cases below are fragments of that Deployment, not manifests. The
hostPath cases add one item to the `volumes` and `volumeMounts` lists above.
The lab script holds the full files, including the bare Pod of 10j. The lab
printed a check line after each case. Those lines are not repeated here.

**10a, the conforming case, is admitted.** The Deployment `ok` above passed a
server-side dry run:

<!-- gate: output -->

```text
deployment.apps/ok created (server dry run)
```

**10b, privileged with `allowPrivilegeEscalation: false`, is refused by the
API server.** The policy never runs, because the API server's own validation
rejects the contradiction first. Field: `privileged: true` and
`allowPrivilegeEscalation: false` in one container's `securityContext`. This
is a deliberate case.

<!-- gate: output -->

```text
The Deployment "priv" is invalid: spec.template.spec.containers[0].securityContext: Invalid value: {...}: cannot set `allowPrivilegeEscalation` to false and `privileged` to true
```

**10c, privileged with `allowPrivilegeEscalation: true`, is refused by the
policy.** This is a deliberate case. To get past the API server's own check,
the lab sets `allowPrivilegeEscalation: true` for this one case. Pod Security
warns, then the policy denies. Field: `privileged: true` with
`allowPrivilegeEscalation: true`.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": privileged (container "app" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "app" must set securityContext.allowPrivilegeEscalatio
The deployments "priv" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: privileged containers are not allowed
```

**10d, the host network namespace, is refused.** Field: `hostNetwork: true`
under `spec.template.spec`. This is a deliberate case.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true)
The deployments "hostnet" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: host namespaces are not allowed
```

**10e, a hostPort, is refused.** Field: `ports: [{containerPort: 8080,
hostPort: 8080}]` on the container. This is a deliberate case.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": hostPort (container "app" uses hostPort 8080)
The deployments "hostport" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: hostPort is not allowed
```

**10f, a hostPath outside `/var/log`, is refused.** Field: a volume with
`hostPath: {path: /etc}`, mounted read-only. This is a deliberate case.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "etc" uses restricted volume type "hostPath")
The deployments "hostetc" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: hostPath only under /var/log, mounted read-only
```

**10g, a read-only hostPath under `/var/log`, is admitted.** Field: a volume
with `hostPath: {path: /var/log}`, mounted with `readOnly: true`. Pod Security
warns about the hostPath volume type. The policy lets it through.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "logs" uses restricted volume type "hostPath")
deployment.apps/logro created (server dry run)
```

**10h, the same hostPath mounted writable, is refused.** This is a deliberate
case. Drop `readOnly: true` from the mount and the policy denies.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": restricted volume types (volume "logs" uses restricted volume type "hostPath")
The deployments "logrw" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: hostPath only under /var/log, mounted read-only
```

**10i, the NET_ADMIN capability, is refused.** Field: `capabilities: {add:
["NET_ADMIN"]}` in the container's `securityContext`. This is a deliberate
case.

<!-- gate: output -->

```text
Warning: would violate PodSecurity "restricted:latest": unrestricted capabilities (container "app" must not include "NET_ADMIN" in securityContext.capabilities.add)
The deployments "netadmin" is invalid: : ValidatingAdmissionPolicy 'p10-11-autopilot-approx' with binding 'p10-11-autopilot-approx' denied request: approximation of an Autopilot rule: NET_ADMIN is not allowed
```

**10j, the same privileged container as a bare Pod, is refused by Pod
Security before the policy runs.** The lab ran a server-side dry run on a
bare Pod, `priv-pod`. It is the `ok` pod template as a bare Pod, with this
container `securityContext` fragment (not a manifest):

```yaml
securityContext:
  privileged: true
  allowPrivilegeEscalation: true
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"]}
```

The rest of the file is in the lab script. Because Pod Security answered
first, the policy's message never appeared.

<!-- gate: output -->

```text
Error from server (Forbidden): error when creating "ap-pod.yaml": pods "priv-pod" is forbidden: violates PodSecurity "restricted:latest": privileged (container "app" must not set securityContext.privileged=true), allowPrivilegeEsc
```

### What the policy cannot check

The five rules are a small part of what Autopilot does. The lab shows that
the approximation behaves as written, on kind. It does not show what GKE does.
The policy cannot check the following:

- **Five rules only.** `externalIPs` Services, GKE-managed namespaces and
  capabilities other than NET_ADMIN are not checked, and Autopilot's other
  controls are not modelled at all.
- **No partner allowlists.** Google lets verified partner containers through
  the privileged and host-namespace rules. The policy cannot tell a partner
  container from any other, so it refuses both.
- **A loose path test.** Google's page describes read-only access under the
  `/var/log/` path prefix. The policy tests `startsWith('/var/log')` with no
  boundary after `log`, so `/var/logs` and `/var/log-x` pass here, and whether
  Autopilot refuses them is not something this chapter checked. The lab did
  not try those paths, and `..` is already refused by the API server's own
  validation.
- **Only some kinds.** It matches Pods, Deployments, DaemonSets and
  StatefulSets. Jobs and CronJobs are not matched.
- **Only labelled namespaces.** The binding applies only where the namespace
  has `p10-11-autopilot-rules: "on"`.
- **No mutation.** Autopilot sets defaults such as requests and seccomp. The
  policy only validates. A mutating policy could set defaults, and this lab
  did not run one.
- **No node-targeting rule.** Autopilot also stops VAP and mutating webhooks
  from targeting nodes, PersistentVolumes, CertificateSigningRequests and
  TokenReviews. A kind cluster has no such limit, so the lab could not show it.
- **No evidence about Autopilot.** A passing case here is not a result from an
  Autopilot cluster. Test Autopilot's behaviour on a cluster you control before
  you rely on any row above.

## Release channels, maintenance windows and node upgrades

Three settings decide when a GKE cluster moves to a new version: the
release channel, the maintenance window and its exclusions, and the node
upgrade strategy. The last subsection shows them in Terraform.

The support window for each minor version is in [10.01][c10-01], at its
lines 372 to 402. This section does not repeat it. For how a version
upgrade is planned on any cluster, read [19.07][c19-07] and
[08.01][c08-01].

### Channels and the version a new cluster gets

GKE has four release channels: Rapid, Regular, Stable and Extended. Regular
is the default. Rapid gets new versions first and is not covered by the GKE
SLA. Extended keeps a minor version for up to 24 months. The "no channel"
option is deprecated and is removed on June 14, 2027, so a cluster that has
no channel today needs one before then. The page says GKE enrolls the
remaining clusters in the Stable channel after that date ([release
channels][rc]).

A new cluster gets the default patch version for its channel. Google picks
that default from the versions the channel has available, and the page does
not say it is the newest one. The page treats the default and the
auto-upgrade target as two separate things. It says the default "can
sometimes be one of the auto-upgrade targets".

The Part 16 README records this happening: since 2026-10-26 the Regular
channel has created new clusters on 1.36.4-gke.2046003 by default, while
1.37.1-gke.1552000 is available in Regular ([Part 16][c16]). A comment in the
example root's `main.tf` says the same. The root in `examples/gke/terraform`
therefore sets `min_master_version` to 1.37.1-gke.1552000, a floor and not a
pin: the cluster does not start below that version, and the channel can still
upgrade it past that.

A new patch version is available at least one week before it becomes an
auto-upgrade target in its channel. A new minor version is available at
least four weeks before it becomes a target on Rapid, and eight weeks before
it becomes a target on Regular and Stable. The same questions for an EKS
cluster are in [14.02][c14-02].

### Windows and exclusions

A cluster has one recurring maintenance window, and automatic upgrades run
inside it. An exclusion is a period that does not repeat and holds back
upgrades. A cluster can have up to 20 exclusions at a time. Each one has a
scope:

- No upgrades holds back all automatic upgrades. The scope can last 90 days
  at most, and the docs recommend under 30.
- No minor upgrades holds back minor version upgrades until the minor
  version's end of support.
- No minor or node upgrades holds back minor version and node upgrades until
  the minor version's end of support.

You can have at most three "no upgrades" exclusions. Together they must leave
at least 48 hours of maintenance availability in any 92-day rolling window.

Control plane repair and Compute Engine maintenance do not respect these
policies. The page says most repairs ignore them, because a cluster left
unrepaired can stop working, and that Compute Engine host maintenance is not
blocked either. An exclusion holds back upgrades, but it does not stop those
two, so do not read a freeze as a guarantee that nothing changes
([maintenance windows and exclusions][mw]).

### Surge and blue-green node upgrades

A Standard node pool has three upgrade strategies:

- Surge is the default. With its defaults, `maxSurge` is 1 and
  `maxUnavailable` is 0. One extra node is added before an old node is
  drained, so the pool never drops below the size it started with.
- Blue-green creates a new "green" set of nodes with the new configuration,
  then evicts workloads from the original "blue" nodes. The blue nodes are
  kept for a soak period, so you can roll back.
- Autoscaled blue-green is in Preview.

Autopilot uses surge. The strategies and their settings are on the
[node pool upgrade strategies][nps] page.

For PodDisruptionBudgets the page says surge upgrades respect them, and the
termination grace period, for up to one hour, and then evict the remaining
Pods. Pods that violate a budget during a blue-green upgrade can be deleted
later, in the phase that deletes the blue pool, which does not respect
budgets. The drain and budget mechanics are in [08.01][c08-01] and
[Part 06 ch.05](../06-production-readiness/05-reliability-and-disruptions.md).

### The same settings in Terraform (cited, not applied)

The arguments below were checked on 2026-12-21 against the `hashicorp/google`
provider 6.50.0 docs for [google_container_cluster][tfc], and the root's lock
file pins that version. The `release_channel` and `min_master_version` lines
are the root's own. The `maintenance_policy` block is not in the root: it is
the provider docs' example. This chapter does not apply any of it.

```hcl
resource "google_container_cluster" "lab" {
  # ...
  min_master_version = "1.37.1-gke.1552000"

  release_channel {
    channel = "REGULAR"
  }

  maintenance_policy {
    recurring_window {
      start_time = "2019-08-01T02:00:00Z"
      end_time   = "2019-08-01T06:00:00Z"
      recurrence = "FREQ=DAILY"
    }
  }
}
```

Each exclusion is a `maintenance_exclusion` block with `exclusion_name`,
`start_time`, `end_time` and an `exclusion_options` block whose `scope` is
`NO_UPGRADES`, `NO_MINOR_UPGRADES` or `NO_MINOR_OR_NODE_UPGRADES`. The times
in the fragment are the provider docs' examples, so set your own.
Removing the `release_channel` block only stops Terraform managing the
channel and does not unenroll the cluster. The provider docs say to set the
channel to `"UNSPECIFIED"` to unenroll it.

## Private clusters, Cloud NAT and what logs cost

### Private nodes and Cloud NAT

On a private cluster the nodes get no external IP address. Cloud NAT gives
them outbound internet access. Private Google Access is enabled automatically
when a cluster is created, unless the cluster uses Shared VPC ([private
clusters][pc]; the concepts are on the [private cluster concepts][pcc]
page). For the EKS side of egress, see [14.08][c14-08].

The example root turns this on with its `private_nodes` variable, which
switches on private nodes and the `nat.tf` file. The provider argument that
makes the nodes private is `enable_private_nodes`, inside
`private_cluster_config`. The Cloud NAT resource takes
`nat_ip_allocate_option` (`AUTO_ONLY` or `MANUAL_ONLY`),
`source_subnetwork_ip_ranges_to_nat` and a `log_config` block with `enable`
and `filter` ([google_compute_router_nat][tfnat]).

The lab ran offline: it tested the example root against the mock provider
with `terraform test`, then scanned it with Trivy. No GKE cluster was
created. The run `private_nodes_bring_cloud_nat_with_them` checks that the
cluster and the node pool both ask for private nodes, and that one Cloud NAT
gateway with `AUTO_ONLY` address allocation exists ([step
3](#step-3-nine-runs)).
Trivy reports GCP-0059, "Clusters should be set to private", on the default
root and not with `private_nodes = true` ([step 6](#step-6-trivy-on-the-root)
and [step 7](#step-7-the-same-scan-with-private-nodes)). Four other findings
remained with it on in that run, among them GCP-0075 about Private Google
Access, which step 7 discusses, and the root has [since fixed
them](#after-step-7-four-of-the-findings-fixed). These checks read
configuration. They do not show a private cluster working, and no node pulled
an image through the NAT.

Cloud NAT is billed three ways. These are the prices on the
[NAT pricing][natp] page, which shows no update date:

- $0.0014 per VM per hour, for up to 32 VMs. Above 32 VMs the gateway costs
  a flat $0.044 per hour.
- $0.045 per GiB processed.
- $0.005 per hour for each external IP.

Processing applies to inbound and outbound bytes. The page also says data
transfer costs to send traffic from the VM out of the network apply too, so
internet egress is billed separately, under Google's network pricing. The
totals below exclude it.

The worked example below uses made-up inputs, for the arithmetic only. Three
nodes run for a month of about 730 hours, the NAT has one external IP, and 100
GiB goes through it in the month.

- VM hours: 3 x 730 x $0.0014 = $3.07
- Processed data: 100 x $0.045 = $4.50
- One IP: 730 x $0.005 = $3.65
- Total: about $11.22 for the month, NAT charges only

### Logging and monitoring cost

Cloud Logging is on by default in new clusters. System logs are required.
Workload logs are on by default, and you can turn them off. API server,
scheduler and the other control plane components are optional. Exclusion
filters cut the volume that is stored ([about logs][al]).

The provider's `logging_config` block takes `enable_components`. The example
root sets only `SYSTEM_COMPONENTS`:

```hcl
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }
```

With only `SYSTEM_COMPONENTS` listed, workload logs are not among the enabled
components. The run `cluster_defaults_are_the_hardened_ones` asserts that
setting ([step 2](#step-2-the-root-and-its-lock-file) shows the suite).

Cloud Monitoring does not charge for ingesting GKE system metrics. This
section does not price any other metrics ([configure logging and
monitoring][clm]).

Logging is priced on the [Cloud Logging pricing][sp] page, which shows no
update date:

- Log storage is $0.50 per GiB, after the first 50 GiB per project each
  month, which is free.
- Vended network logs are $0.25 per GiB.
- Retention beyond 30 days is $0.01 per GiB-month.

The worked example below uses a made-up input, 120 GiB of logs in one project
in one month, for the arithmetic only:

- Billable ingestion: 120 - 50 = 70 GiB, and 70 x $0.50 = $35.00
- Retention: if those 70 GiB are kept for a month beyond the first 30 days,
  70 x $0.01 = $0.70. The free 50 GiB applies to the storage charge. Retention
  beyond 30 days is charged on every GiB you keep that long, so keeping all
  120 GiB would cost 120 x $0.01 = $1.20.

The EKS side of the same cost question is in [14.05][c14-05].

## GKE's Gateway policy objects against Envoy Gateway

[10.04](04-cloud-networking-and-load-balancing.md) turned on Gateway API for a
GKE cluster and recorded the `gke-l7-*` GatewayClasses that came with it. This
section does not repeat that. It covers the policy objects GKE adds on top of
the Gateway API resources, and then runs the portable part of the same
resources on Cilium.

This chapter did not run a GKE cluster. The GKE policy facts below are cited
from Google's documentation, not run. The Cilium half was run.

### What 10.04 observed

10.04 enabled the Gateway API with `--gateway-api=standard` and recorded
that the `gke-l7-*` GatewayClasses appeared on a later check (run on GKE
1.37.1-gke.1552000, 2026-11-04). It recorded nothing about policy objects, so
the policy table below is new here, and it is a comparison of intent, not a
test.

The [capabilities page][gke-gw-cls] (dated 2026-12-17) names these classes:
`gke-l7-global-external-managed`, `gke-l7-regional-external-managed`,
`gke-l7-rilb` and `gke-l7-gxlb`, the multi-cluster variants that end in `-mc`,
and `gke-l7-cross-regional-internal-managed-mc`.

### Policies GKE adds

GKE attaches its own policy objects to Gateway API resources. All three are in
the `networking.gke.io/v1` API group. Each one must be in the same namespace as
the object it targets ([source][gke-gw]).

- `GCPGatewayPolicy` attaches to a Gateway.
- `GCPBackendPolicy` attaches to a Service, a ServiceImport or an
  InferencePool. It sets `timeoutSec`, `connectionDraining`, `logging` and a
  Cloud Armor `securityPolicy`, among other fields.
- `HealthCheckPolicy` sets the health check for a backend. It has
  `checkIntervalSec`, `timeoutSec`, thresholds and a protocol (http, https,
  http2, grpc or tcp). The page's own text on `checkIntervalSec` disagrees
  with itself: Google Cloud's default is 15 seconds with no policy, and the
  prose says a policy that omits the field gets 5 seconds. Set it
  explicitly.

Two rules matter when you write these:

- There is one GCPBackendPolicy per protocol per target. If two exist for the
  same target and protocol, the oldest one wins. Check for a stale policy
  before you change a newer one, or the change has no effect.
- `BackendTLSPolicy` is the standard Gateway API object for TLS to a backend.
  It is not a GKE object.

A Gateway also needs a VPC-native cluster and the HttpLoadBalancing add-on. The
regional GatewayClasses need a proxy-only subnet
([source][gke-gw-cls]).

The table sets each GKE field against the Envoy Gateway side. Envoy Gateway's
`BackendTrafficPolicy` is a `v1alpha1` extension in the
`gateway.envoyproxy.io` group, and
[02.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md) ran it.
The GKE side is cited, not run. Fields that 02.08 did not run, or that this
chapter has no source for, say so.

| Setting | GKE (cited) | Envoy Gateway (02.08) |
|---|---|---|
| Object and API | `GCPBackendPolicy`, `networking.gke.io/v1` | `BackendTrafficPolicy`, `gateway.envoyproxy.io/v1alpha1` |
| Attaches to | Service, ServiceImport or InferencePool | `targetRefs`; 02.08 targets an HTTPRoute |
| Timeout (not equivalent) | `timeoutSec` (what it bounds is not sourced here) | `timeout.http.streamIdleTimeout` (02.08 ran it) |
| Retries | No retry field in this chapter's sources | `retry` (02.08 ran it) |
| Health checks | `HealthCheckPolicy`: `checkIntervalSec` (15 s with no policy, 5 s when a policy omits it, so set it), `timeoutSec`, thresholds, and http, https, http2, grpc or tcp | `healthCheck.active` (02.08 did not run it); passive outlier detection (02.08 ran it) |
| Connection draining | `connectionDraining` | Not covered in 02.08 |
| WAF and edge protection | Cloud Armor `securityPolicy` | None in this comparison; Cloud Armor is Google Cloud only |
| Backend TLS | Not a GKE policy: `BackendTLSPolicy` is the Gateway API object | Not run in 02.08, which used plaintext h2c and HTTP |

Two practical differences follow. GKE's health checks belong to Google's load
balancer, so a `HealthCheckPolicy` changes what that load balancer probes,
while Envoy Gateway's checks run in the Envoy proxy you operate. And a GKE
policy must sit in its target's namespace, with one `GCPBackendPolicy` per
protocol per target, so a stale policy can mask a new one.

### What is portable

The Gateway API resources themselves are covered in [02.05][c0502]. The
portable half runs the same kinds of object on Cilium 1.20.6, with
`kubeProxyReplacement` on, and the Gateway API v1.6.3 CRDs. Cilium's page
lists the prerequisites: `kubeProxyReplacement=true`, the L7 proxy
(`l7Proxy=true`, the default), the v1.6.3 CRDs, and an environment that can
serve a Service of type LoadBalancer ([Cilium][cilium-gw], doc date
2026-12-20). The newest Gateway API release on 2026-12-21 is v1.7.1. The lab
uses v1.6.3 because it is the version Cilium 1.20's page names
([release][gwapi-163]).

Part B of the hands-on installs Cilium and runs the lab's Gateway and route on
it, in [step 11](#step-11-cilium-is-ready) to
[step 13](#step-13-a-gateway-and-an-httproute). The `cilium` GatewayClass was
Accepted. The Gateway took the address `198.51.100.0` from a
`CiliumLoadBalancerIPPool`, the route was Accepted, and
`/api/catalog/hostname` answered `catalog` after the prefix rewrite, with an
`x-route: catalog` header added. A Host the route does not name got a 404.
In one earlier run Envoy did not serve the route on the first try, so the lab
retries (see [what did not work](#what-did-not-work-the-first-time)). In the
recorded run the first try returned 200. The commands, the manifests
and the output are in those steps and are not repeated here.

### What moved between the controllers, and what did not

The lab's Gateway and route are Gateway API objects. These parts are the
standard API, so the same text should work on either controller, though only
the Cilium side ran:

- The `Gateway` and `HTTPRoute` kinds and their `gateway.networking.k8s.io`
  API version.
- The route's rules: the hostname match, the path prefix rewrite and the
  added header.
- The two conditions the lab checked, `Accepted` on the route and
  `Programmed` on the Gateway.

Several things did not move:

- The GatewayClass name. The lab's class is `cilium`. On GKE the classes are
  `gke-l7-*`.
- The controller behind the class. On the lab it is Cilium's gateway
  controller, running an Envoy proxy as the `cilium-envoy` DaemonSet. On GKE
  it is a Google Cloud load balancer.
- The address source. The lab takes its address from a
  `CiliumLoadBalancerIPPool`, from a documentation range, because kind has no
  cloud load balancer. On GKE the address belongs to the Google Cloud load
  balancer that the class creates (cited, not run).
- The policy objects. `GCPGatewayPolicy`, `GCPBackendPolicy` and
  `HealthCheckPolicy` exist only on GKE. The lab has no equivalent.
- The cluster prerequisites. Cilium needs `kubeProxyReplacement` and
  something that gives a LoadBalancer Service an address, which the lab does
  with LB-IPAM. GKE needs a VPC-native cluster and the HttpLoadBalancing
  add-on, and the regional classes need a proxy-only subnet.

## Dataplane V2 policy logging beside Hubble

Dataplane V2 is GKE's dataplane built on Cilium and eBPF. Its agent is the
`anetd` DaemonSet in kube-system. It is on by default for new Autopilot
clusters, and the legacy dataplane is Calico
([source][dpv2]).

Network policy logging is built into Dataplane V2. One object, `NetworkLogging`
(`networking.gke.io/v1alpha1`), controls it. The object is named `default`,
there is one per cluster, and the name cannot change. GKE creates `default`
automatically in new Dataplane V2 clusters, so what matters is what its spec
says. The spec has
`cluster.allow` and `cluster.deny` blocks. Each block has `log` and `delegate`
settings.

To log an allow decided by a policy, `delegate` must be on and the allowing
policy carries an annotation. Denies work the same way with a namespace
annotation. The namespace form is this fragment:

```yaml
metadata:
  annotations:
    policy.network.gke.io/enable-deny-logging: "true"
```

Entries go to Cloud Logging under the log name `policy-action`, with resource
type `k8s_node`. A filter for denies is `jsonPayload.disposition="deny"`. Each
entry has a `connection` block (source and destination IP and port, protocol,
direction), source and destination endpoint information, the `disposition`
and the matching `policies`. On Standard clusters a copy is also kept on the
node at `/var/log/network/policy_action.log*`, with 10 MB per file and five
previous files kept ([source][npl]).

Generating these logs has no charge of its own. Cloud Logging storage and
network log charges still apply ([pricing][logprice]).

The lab's Hubble check runs beside it ([step 14](#step-14-hubble)). Hubble is
reached through a port-forward to the relay on port 4245, set up as in
[Cilium's Hubble page][hubble]. With the default-deny policy in place, one
client with the allowing label and one without it each called `catalog`. Hubble
recorded `client-denied -> catalog DROPPED POLICY_DENIED`, `client-ok ->
catalog FORWARDED`, and `reserved:ingress -> ui FORWARDED` for the Gateway's
traffic. The two records are different formats from the same Cilium family. A
Hubble line is not a GKE log line:

| | Hubble in the lab (run) | GKE `policy-action` record (cited) |
|---|---|---|
| Where you read it | `hubble observe` through the relay | Cloud Logging, log name `policy-action`, resource type `k8s_node` |
| Verdict | `FORWARDED` or `DROPPED`, with a drop reason such as `POLICY_DENIED` | the `disposition` field; the deny filter is `jsonPayload.disposition="deny"` |
| The flow | source and destination, by Pod name or reserved label, in the lab's filter | a `connection` block (source and destination IP and port, protocol, direction) and source and destination endpoint information |
| The policy | not printed by the lab's filter | the matching `policies` |
| How long it lasts | a ring buffer, which held 513 of 4,095 flows when the lab looked | Cloud Logging, with its charges; on Standard, node files of 10 MB with five previous kept |
| How you turn it on | `hubble.enabled` and `hubble.relay.enabled` in the Helm values | the `NetworkLogging` object `default`, and annotations on policies or namespaces |

A query written for one does not match the other. When you move a denial
check from the lab to GKE, rewrite the query against the `policy-action` log,
and expect to learn the real record's shape on a cluster, because the lab saw
none.

## Backup for GKE against Velero

Backup for GKE has two parts. A control plane API takes and restores backups,
and an in-cluster agent, a GKE add-on, does the work inside each cluster
([source][bfg]).

A backup holds two kinds of data:

- a configuration backup, the manifests read from the API server, and
- a volume backup, the snapshots of the PersistentVolumeClaims.

A restore can go to another cluster or to another project. Transformation
rules change objects during the restore. The target cluster must already exist
and must already run the agent.

The guide covers the same job with Velero. [08.06][c0806] runs a restore drill
and a cluster migration, and [14.14][c1414] covers backup and restore with
Velero on EKS. The comparison below uses only what those chapters and Google's
page say. Cells that say "not sourced" are questions to put to a cluster.

| | Backup for GKE (cited) | Velero (08.06) |
|---|---|---|
| What runs it | A control plane API and an agent that is a GKE add-on | Velero, installed and operated by you in the cluster |
| What a backup holds | A configuration backup (manifests from the API server) and a volume backup (snapshots of PVCs) | Cluster objects and volumes; the lab moved volume bytes to a bucket through Kopia |
| Where the record lives | Not sourced here | In object storage, which Velero treats as the source of truth |
| Restore elsewhere | To another cluster or project; the target cluster must already exist and run the agent | A second cluster pointed at the same bucket sees the same backups |
| Changing objects at restore | Transformation rules | Not covered in 08.06 |
| Cost | Not sourced for this chapter | Not compared here |

Whichever tool you pick, a backup you have not restored is a guess. 08.06 makes
that point and runs the drill, and the same drill applies to Backup for GKE.
This chapter did not run it.

## Binary Authorization against Kyverno

Binary Authorization enforces a policy at deploy time, and attestations are
its common use case. Google's overview lists GKE, Cloud Run, Cloud Service Mesh
and GDC as the places it enforces ([overview][ba]). It works on both Autopilot
and Standard clusters. Its cluster evaluation mode is
`PROJECT_SINGLETON_POLICY_ENFORCE`, so the policy is one for the project
([creating a cluster][bacl]). Continuous validation, which checks platform
policies on running workloads, is in Preview.

A policy sets an evaluation mode and an enforcement mode.

- Evaluation modes: `ALWAYS_ALLOW`, `ALWAYS_DENY` and `REQUIRE_ATTESTATION`
  ([policy YAML reference][bayaml]).
- Enforcement modes: `ENFORCED_BLOCK_AND_AUDIT_LOG` blocks the deploy and logs
  it. `DRYRUN_AUDIT_LOG_ONLY` logs the decision and lets the deploy through.

Start a new policy in `DRYRUN_AUDIT_LOG_ONLY`, read the audit log, and only then
switch to `ENFORCED_BLOCK_AND_AUDIT_LOG`.

Break-glass is the path for an emergency deploy that the policy would stop. The
Pod carries the label below. Each use writes an event to Cloud Audit Logs
([break-glass][bg], page dated 2026-12-10).

```yaml
metadata:
  labels:
    image-policy.k8s.io/break-glass: "true"
```

Treat every break-glass use as a finding. Review the audit event the same day,
and record the reason in the same place you record an exception.

Kyverno's `verifyImages` rule asks a similar question inside the cluster. In
[05.07][c0507] it checks an image's signature against a key or an identity,
and it runs in a webhook that you install, which can be down. [15.03][c1503]
covers the signing that such a check depends on. The two differ in where the
decision lives and in what is checked:

| | Binary Authorization (cited) | Kyverno `verifyImages` (05.07, 15.03) |
|---|---|---|
| Where the policy lives | The project's policy, when the cluster uses `PROJECT_SINGLETON_POLICY_ENFORCE` | Kubernetes policy objects in your cluster |
| What it checks | Attestations are the common use case, with the evaluation modes above | A signature, against a key or an identity |
| Where it runs | Google's deploy-time enforcement on GKE, Cloud Run, Cloud Service Mesh and GDC | A webhook you install and keep available |
| Signature check | Continuous validation's Sigstore check: Preview, logs only, Artifact Registry only | `verifyImages`, which can block at admission |
| Dry run | `DRYRUN_AUDIT_LOG_ONLY` | An audit mode, covered in 05.07 |
| Emergency bypass | Break-glass label, logged in Cloud Audit Logs | Not covered here |

Binary Authorization enforcement is attestor-based. Continuous validation
(Preview, monitoring only, Artifact Registry only) adds checks including a
Sigstore signature check ([Sigstore check][bacv], page dated 2026-12-11), so
it can report unsigned images but does not block them. Choose by where you
want the decision to live and what your build produces: attestations,
signatures, or both. Neither was run here.

## Hands-on: the GKE root under terraform test, and a scanner

**Run it with its script.** The blocks below show what
[labs/10-11.sh](../examples/security-lab/labs/10-11.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/10-11.sh`.
It downloads and verifies the tools, builds `tfbad`, `tfscan` and
`private.tfvars`, keeps its own kubeconfig and checks the kubectl context.
The blocks are an excerpt of what it ran, and several depend on files and
variables that only the script creates (`tfbad`, `tfscan`, `private.tfvars`,
`dl/gwapi.yaml`, `dl/cilium.tgz`, `$GW` and `mem.txt`). If you copy one by
hand, do it only with `KUBECONFIG` exported before step 8 (`export
KUBECONFIG=$PWD/kubeconfig`), so that the `kind-p10-11-c` cluster that step 8
creates goes into that file and not into your default kubeconfig, and check
that `kubectl config current-context` prints `kind-p10-11-c`. Several of the
steps create cluster-scoped objects in whatever context is current.

Steps 2 to 7 are recorded on the GKE root as it was at commit `9fd08a7`, and
the script reads that version from git history, not from your checkout. On a
shallow checkout it makes a blobless clone of this repository to get it. The
root has changed since: [after step
7](#after-step-7-four-of-the-findings-fixed) records the change.

The lab has two parts. Part A, steps 1 to 7, checks the GKE root's settings
without a Google account: it runs the root's `terraform test` suite against a
mock provider, plants a regression to see the suite fail, and scans the root
with Trivy. Part B, steps 8 to 15, builds a one-node kind cluster with Cilium
and runs the Autopilot approximation, a Gateway and Hubble on it. Nothing in
either part reaches a cloud. The script is [labs/10-11.sh][lab], and it stops
if `DOCKER_HOST` points at a remote engine.

### Lab header

Tier A. Part A needs no cluster. Part B makes its own kind cluster,
`p10-11-c`, with one node, no default CNI and kube-proxy off, in its own
kubeconfig file. The script refuses to run if a cluster of that name exists
and checks that the kubectl context starts with `kind-`. Run it only on a
machine whose Docker engine you own.

The runner's recording header says "a kind cluster of 0 nodes". That text is
generic. The job ran with `cluster=none`, so the runner made no cluster, and
the script made its own, `p10-11-c`. The node count in the header does not
describe Part B.

The versions in this run:

- Terraform 1.17.3, with the hashicorp/google provider at 6.50.0 from the
  lock file. [10.07](07-iac-scanning-and-cloud-iam-guardrails.md) pins the
  same Terraform version. Repository CI uses 1.14.8 for `fmt` and `validate`
  and does not run `terraform test` on this root.
- Trivy 0.76.1.
- kind v0.33.0, with node image `kindest/node:v1.37.0`, pinned by digest in
  `examples/security-lab/kind`.
- kubectl v1.37.2, Helm v3.22.1, Cilium 1.20.6, Gateway API CRDs v1.6.3 and
  the Hubble CLI v1.20.6.
- agnhost 2.56 and curl 8.22.0, both pinned by digest.

Steps 7a to 7f come from a second script, [labs/10-11-scan-fix.sh][lab-fix]
(run it with `bash full-guide/examples/security-lab/labs/10-11-scan-fix.sh`),
recorded on 2026-12-23 on a runner with no cluster ([run
51213035378][run-fix]). It uses the same Terraform and Trivy pins. After
`labs/10-11.sh` was changed to read the old root from history, it was run
again, and its output for steps 1 to 7 was identical to the committed
transcript ([run 51210289620][run-again]).

Steps 1 to 15 were recorded on a GitHub-hosted runner with 4 vCPU and about
16 GiB of memory. It is the seventh run of this lab: [run 50863842721][run]. It
made 26 checks, and the script took about 2.5 minutes, longer on a slow link
because of the tool and provider downloads. Nothing reaches a cloud. The mock
provider makes no Google API call, and the scan reads files.

The measured memory of the runner's one-node cluster, from the footprint step
of the same run:

- the node container's working set peaked at 1110 MiB in 27 samples, one
  every 3 seconds, and the lab's check compares that with 1.8 GiB;
- `docker stats` showed 1.08 GiB at the end, and the 21 containers on the
  node had 824 MiB of working set together, so the aim of under 1.8 GiB of
  Pods holds;
- the cgroup `memory.peak` was 2920 MiB. That figure includes page cache from
  unpacking images, so it is higher than the working set.

Every download is checked against a published SHA-256, and a mismatch ends the
run. The provider is checked by the read-only lock file.

What did not work the first time: before the first runner run, Part A's
plan-time assertion on the service account failed with `Unknown condition
value`. That is why the run applies that assertion in memory. The rest is in
[what did not work](#what-did-not-work-the-first-time), after Part B.

### Part A, step 1: the tools

Each tool is at a pinned release. The lab script checks each download and
prints the result. These are the lines from this run:

<!-- gate: output -->
```
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
terraform 1.17.3: sha256 c020da3e2b9e6ab1... matches the pin and the published file
trivy 0.76.1: sha256 c7cbe3137fb8a48a... matches the pin and the published file
hubble v1.20.6: sha256 58859137eee20640... matches the pin and the published file
Gateway API v1.6.3 standard-install.yaml: sha256 356c2b8e286a964d... matches the pin and the digest on the release page
cilium chart 1.20.6: sha256 f7039072dc5b78e0... matches the pin and the digest in the repository index
```

Check the versions on your own shell:

```bash
kind version; helm version --short; kubectl version --client | head -1; terraform version | head -1; trivy --version | head -1; hubble version 2>&1 | head -1
```

<!-- gate: output -->
```
kind v0.33.0 go1.26.7 linux/amd64
v3.22.1+gd6c1a0e
Client Version: v1.37.2
Terraform v1.17.3
Version: 0.76.1
hubble v1.20.6@HEAD-f88b0fe compiled with go1.27.4 on linux/amd64
```

The Terraform binary is the one
[10.07](07-iac-scanning-and-cloud-iam-guardrails.md) pins. The root you test
is [the GKE root](../examples/gke/terraform/) as it was at commit `9fd08a7`,
and its suite is [`tests/gke.tftest.hcl`][suite], added with this chapter (the
linked file is the current one, with two more runs). The repository's CI runs
`fmt` and `validate` on that root with Terraform 1.14.8 and does not run
`terraform test`; the lab does. The file passes `terraform fmt -check` and uses
nothing newer than Terraform 1.7.

### Step 2: the root and its lock file

Copy the root into a scratch directory named `tfroot`. Then install the
provider that the lock file pins, read-only. The `-lockfile=readonly` flag
makes `init` fail if it would change the lock file, so the provider version
and hashes are the ones committed in the root.

```bash
ls tfroot tfroot/tests | tr '\n' ' '; echo
grep -A2 'provider "registry.terraform.io/hashicorp/google"' tfroot/.terraform.lock.hcl | head -3
(cd tfroot && terraform init -input=false -no-color -lockfile=readonly 2>&1 | grep -E 'Installing|Installed|Terraform has been')
```

<!-- gate: output -->
```
tfroot: Makefile budget.tf gpu.tf main.tf nat.tf outputs.tf terraform.tfvars.example tests variables.tf versions.tf  tfroot/tests: gke.tftest.hcl 
provider "registry.terraform.io/hashicorp/google" {
  version     = "6.50.0"
  constraints = "~> 6.0"
- Installing hashicorp/google v6.50.0...
- Installed hashicorp/google v6.50.0 (signed by HashiCorp)
Terraform has been successfully initialized!
```

The suite is one file, shown whole below as it was at commit `9fd08a7`. It is
an ordinary `.tftest.hcl` file, and each `run` block is one test.

```hcl
# Offline tests for the GKE root in this directory. Run them with
#
#   terraform init -input=false -lockfile=readonly && terraform test
#
# `mock_provider "google"` replaces the Google provider for the whole file, so
# no run reaches a Google API and no credentials are read. The provider
# plugin is still downloaded by `terraform init`, because the mock needs its
# schema. Every run below sets `command = plan` except the two that need an
# object's computed value, which apply in memory against the mock.
#
# What a pass means: the configuration produces the settings below. It does
# not mean GKE accepts them; only a real cluster shows that.

mock_provider "google" {}

variables {
  project_id       = "example-project"
  authorized_cidrs = ["203.0.113.7/32"]
}

run "cluster_defaults_are_the_hardened_ones" {
  command = plan

  assert {
    condition     = google_container_cluster.lab.workload_identity_config[0].workload_pool == "example-project.svc.id.goog"
    error_message = "Workload Identity must be on, with the project's pool"
  }
  assert {
    condition     = google_container_cluster.lab.datapath_provider == "ADVANCED_DATAPATH"
    error_message = "the cluster must use Dataplane V2"
  }
  assert {
    condition     = google_container_cluster.lab.release_channel[0].channel == "REGULAR"
    error_message = "the cluster must be enrolled in a release channel"
  }
  assert {
    condition     = google_container_cluster.lab.deletion_protection == false
    error_message = "the lab cluster must be destroyable"
  }
  assert {
    condition     = toset(google_container_cluster.lab.logging_config[0].enable_components) == toset(["SYSTEM_COMPONENTS"])
    error_message = "log only system components, workload logs are billed per GiB"
  }
  assert {
    condition     = google_container_cluster.lab.master_authorized_networks_config[0].gcp_public_cidrs_access_enabled == false
    error_message = "Google Cloud public addresses must not reach the control plane"
  }
  assert {
    condition = (
      google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_authenticated == false &&
      google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_unauthenticated == false
    )
    error_message = "system:authenticated and system:unauthenticated must not hold insecure bindings"
  }
}

run "nodes_are_shielded_and_use_the_metadata_server_of_workload_identity" {
  # apply, in memory against the mock: the service account's e-mail address is
  # computed, so a plan cannot compare it with the pool's setting
  command = apply

  assert {
    condition     = google_container_node_pool.primary.node_config[0].workload_metadata_config[0].mode == "GKE_METADATA"
    error_message = "node pods must reach the GKE metadata server, not the VM's"
  }
  assert {
    condition = (
      google_container_node_pool.primary.node_config[0].shielded_instance_config[0].enable_secure_boot &&
      google_container_node_pool.primary.node_config[0].shielded_instance_config[0].enable_integrity_monitoring
    )
    error_message = "nodes must be shielded VMs with secure boot"
  }
  assert {
    condition     = google_container_node_pool.primary.node_config[0].service_account == google_service_account.nodes.email
    error_message = "nodes must run as the dedicated service account, not the Compute Engine default"
  }
}

run "default_is_a_public_node_cluster_with_no_nat_and_no_extras" {
  command = plan

  assert {
    condition     = length(google_compute_router_nat.nat) == 0 && length(google_compute_router.nat) == 0
    error_message = "no NAT without private nodes"
  }
  assert {
    condition     = length(google_container_cluster.lab.private_cluster_config) == 0
    error_message = "private nodes are off by default"
  }
  assert {
    condition     = length(google_container_cluster.lab.binary_authorization) == 0 && length(google_container_cluster.lab.database_encryption) == 0
    error_message = "Binary Authorization and application-layer Secret encryption are opt-in"
  }
  assert {
    condition     = length(google_container_node_pool.gpu) == 0 && length(google_billing_budget.lab) == 0
    error_message = "no GPU pool and no budget unless asked for"
  }
}

run "private_nodes_bring_cloud_nat_with_them" {
  command = plan

  variables {
    private_nodes = true
  }

  assert {
    condition     = google_container_cluster.lab.private_cluster_config[0].enable_private_nodes
    error_message = "the cluster must create private nodes"
  }
  assert {
    condition     = google_container_node_pool.primary.network_config[0].enable_private_nodes
    error_message = "the node pool must create private nodes"
  }
  assert {
    condition     = length(google_compute_router_nat.nat) == 1 && google_compute_router_nat.nat[0].nat_ip_allocate_option == "AUTO_ONLY"
    error_message = "private nodes need one Cloud NAT gateway or they cannot pull images"
  }
}

run "binary_authorization_and_kms_when_asked_for" {
  command = plan

  variables {
    enable_binauthz = true
    secrets_kms_key = "projects/example-project/locations/asia-south1/keyRings/lab/cryptoKeys/secrets"
  }

  assert {
    condition     = google_container_cluster.lab.binary_authorization[0].evaluation_mode == "PROJECT_SINGLETON_POLICY_ENFORCE"
    error_message = "Binary Authorization must enforce the project policy"
  }
  assert {
    condition     = google_container_cluster.lab.database_encryption[0].state == "ENCRYPTED"
    error_message = "Secrets must be encrypted with the key"
  }
}

run "gpu_pool_scales_from_zero_and_is_tainted" {
  command = plan

  variables {
    enable_gpu_pool = true
  }

  assert {
    condition     = google_container_node_pool.gpu[0].autoscaling[0].min_node_count == 0
    error_message = "the GPU pool must scale to zero"
  }
  assert {
    condition     = anytrue([for t in google_container_node_pool.gpu[0].node_config[0].taint : t.key == "nvidia.com/gpu" && t.effect == "NO_SCHEDULE"])
    error_message = "GPU nodes must repel Pods that do not ask for a GPU"
  }
}

run "budget_has_three_thresholds_and_reads_the_project_number" {
  command = apply

  variables {
    billing_account_id = "000000-000000-000000"
  }

  assert {
    condition     = length(google_billing_budget.lab) == 1 && length(google_billing_budget.lab[0].threshold_rules) == 3
    error_message = "the budget alerts at 50, 90 and 100 percent"
  }
  assert {
    condition     = length(google_billing_budget.lab[0].budget_filter[0].projects) == 1
    error_message = "the budget is filtered to one project"
  }
}

run "an_empty_authorized_networks_list_is_refused_before_planning" {
  command = plan

  variables {
    authorized_cidrs = []
  }

  expect_failures = [var.authorized_cidrs]
}

run "a_cluster_name_that_breaks_the_service_account_id_limit_is_refused" {
  command = plan

  variables {
    cluster_name = "a-cluster-name-that-is-far-too-long"
  }

  expect_failures = [var.cluster_name]
}
```

### Step 3: nine runs

Run the suite. The nine `run` blocks are the nine tests.

```bash
(cd tfroot && terraform test -no-color 2>&1); echo "exit=$?"
```

<!-- gate: output -->
```
tests/gke.tftest.hcl... in progress
  run "cluster_defaults_are_the_hardened_ones"... pass
  run "nodes_are_shielded_and_use_the_metadata_server_of_workload_identity"... pass
  run "default_is_a_public_node_cluster_with_no_nat_and_no_extras"... pass
  run "private_nodes_bring_cloud_nat_with_them"... pass
  run "binary_authorization_and_kms_when_asked_for"... pass
  run "gpu_pool_scales_from_zero_and_is_tainted"... pass
  run "budget_has_three_thresholds_and_reads_the_project_number"... pass
  run "an_empty_authorized_networks_list_is_refused_before_planning"... pass
  run "a_cluster_name_that_breaks_the_service_account_id_limit_is_refused"... pass
tests/gke.tftest.hcl... tearing down
tests/gke.tftest.hcl... pass

Success! 9 passed, 0 failed.
exit=0
```

Three things in the file do the work.

`mock_provider "google" {}` replaces the Google provider for the whole file.
Each run plans the root against the mock, so the assertions read the values
Terraform would send, and no Google API call is made. The provider plugin is
still downloaded, because the mock needs its schema. That is why step 2 runs
`init` first.

`command = plan` computes the configuration without creating anything. Two
runs use `command = apply` instead. They apply in memory against the mock.
The node run checks the service account's e-mail address, which is known only
after the account exists, so a plan cannot resolve it. That is the reason for
the failure described in the lab header. The budget run also applies, because
the budget filter reads the project number from a `google_project` data source.

`expect_failures` turns a refusal into a pass. The last two runs set a bad
input and list the variable that should refuse it, `var.authorized_cidrs` or
`var.cluster_name`. The run passes only if that variable fails validation. If
the input were accepted, the run would fail. The
[Terraform test reference][tftest]
documents `expect_failures`, and the pattern itself, a mock provider and a
suite of `plan` runs, is in [10.07 Part 3][p10-07-p3].
This section does not repeat it.

### Step 4 (deliberate): a planted regression

This step breaks the root on purpose. A copy of the root, `tfbad`, switches
`enable_insecure_binding_system_unauthenticated` from `false` to `true`. The
suite should fail on that one assertion.

```bash
diff tfroot/main.tf tfbad/main.tf
(cd tfbad && terraform test -no-color >../bad.txt 2>&1; echo "exit=$?")
head -22 bad.txt
tail -3 bad.txt
```

<!-- gate: output -->
```
164c164
<     enable_insecure_binding_system_unauthenticated = false
---
>     enable_insecure_binding_system_unauthenticated = true
exit=1
tests/gke.tftest.hcl... in progress
  run "cluster_defaults_are_the_hardened_ones"... fail

Error: Test assertion failed

  on tests/gke.tftest.hcl line 49, in run "cluster_defaults_are_the_hardened_ones":
  49:     condition = (
  50:       google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_authenticated == false &&
  51:       google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_unauthenticated == false
  52:     )
    ├────────────────
    │ google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_authenticated is false
    │ google_container_cluster.lab.rbac_binding_config[0].enable_insecure_binding_system_unauthenticated is true

system:authenticated and system:unauthenticated must not hold insecure
bindings
  run "nodes_are_shielded_and_use_the_metadata_server_of_workload_identity"... pass
  run "default_is_a_public_node_cluster_with_no_nat_and_no_extras"... pass
  run "private_nodes_bring_cloud_nat_with_them"... pass
  run "binary_authorization_and_kms_when_asked_for"... pass
  run "gpu_pool_scales_from_zero_and_is_tainted"... pass
  run "budget_has_three_thresholds_and_reads_the_project_number"... pass
tests/gke.tftest.hcl... fail

Failure! 8 passed, 1 failed.
```

The failing assertion is the one that names the setting. The error message
the file gives is "system:authenticated and system:unauthenticated must not
hold insecure bindings", and the failure output prints both values. The
other eight runs still pass. The suite fails because one assertion fails, and
the exit code is 1, so a pipeline that runs `terraform test` would stop. The
lab checked that the planted regression fails the test. It did.

### Step 5 (deliberate): a value only GKE can judge

This step passes a machine type that does not exist. It is deliberate, to
show what the suite cannot check.

```bash
(cd tfroot && terraform test -no-color -var machine_type=not-a-machine-type 2>&1 | tail -3)
```

<!-- gate: output -->
```
tests/gke.tftest.hcl... pass

Success! 9 passed, 0 failed.
```

The suite passes, so the mock accepts a machine type that GKE would refuse.
A pass proves that the root produces the settings the assertions name, and
nothing more. The file's own header says the same: "It does not mean GKE
accepts them; only a real cluster shows that." A pass here does not prove
that the machine type exists, that the node pool can be created, that quota or
IAM allow it, or that an organisation policy permits it. Those checks need a
real GKE project, and this chapter used none. Part B below answers different
questions on a kind cluster.

### Step 6: Trivy on the root

Trivy scans the root's Terraform files for misconfigurations, as it does in
[10.07](07-iac-scanning-and-cloud-iam-guardrails.md). The lab runs it with
`--skip-check-update`, so it uses the checks built into the binary and does
not download a newer check bundle. The release is
[Trivy 0.76.1](https://github.com/aquasecurity/trivy/releases/tag/v0.76.1).
The command prints one line per finding, with its ID, severity, resource and
title.

```bash
(cd tfscan && trivy config --quiet --skip-check-update --format json . | jq -r '.Results[] | select(.Misconfigurations) | .Misconfigurations[] | "\(.ID) \(.Severity) \(.CauseMetadata.Resource): \(.Title[0:60])"' | sort)
```

<!-- gate: output -->
```
GCP-0029 LOW google_compute_subnetwork.lab: VPC flow logs should be enabled for all subnetworks
GCP-0054 LOW google_container_node_pool.primary: Ensure Container-Optimized OS (cos) is used for Kubernetes E
GCP-0059 MEDIUM google_container_cluster.lab: Clusters should be set to private
GCP-0075 LOW google_compute_subnetwork.lab: Google Compute Subnetwork with Private Google Access Disable
GCP-0076 MEDIUM google_compute_subnetwork.lab: Google Compute Subnetwork Logging Disabled
```

Five findings on the default root: three LOW and two MEDIUM. GCP-0059 is the
one the root's `private_nodes` variable is for: the cluster has public nodes,
and the scanner says so. The other four are about the node image (GCP-0054) and
the subnetwork (GCP-0029, GCP-0075 and GCP-0076). Trivy reads only the files
it is given, so these are findings about the configuration as written, not
about a live project. The titles above are cut at 60 characters by the
lab's `jq`.

### Step 7: the same scan with private nodes

The same scan with `private_nodes = true` in a variable file. The lab's
`private.tfvars` holds three values:

```bash
cat private.tfvars
```

<!-- gate: output -->
```
project_id       = "example-project"
authorized_cidrs = ["203.0.113.7/32"]
private_nodes    = true
```

```bash
(cd tfscan && trivy config --quiet --skip-check-update --tf-vars ../private.tfvars --format json . | jq -r '.Results[] | select(.Misconfigurations) | .Misconfigurations[] | "\(.ID) \(.Severity) \(.CauseMetadata.Resource): \(.Title[0:60])"' | sort)
```

<!-- gate: output -->
```
GCP-0029 LOW google_compute_subnetwork.lab: VPC flow logs should be enabled for all subnetworks
GCP-0054 LOW google_container_node_pool.primary: Ensure Container-Optimized OS (cos) is used for Kubernetes E
GCP-0075 LOW google_compute_subnetwork.lab: Google Compute Subnetwork with Private Google Access Disable
GCP-0076 MEDIUM google_compute_subnetwork.lab: Google Compute Subnetwork Logging Disabled
```

With private nodes on, GCP-0059 goes away and four findings remain. That is
the finding the root's variable controls, and the scan confirms it. The
`private.tfvars` file is read with `--tf-vars`, which Trivy 0.76.1 supports.

GCP-0075 does not go away, and it is worth a second look. The scanner reads
the subnetwork resource, where the root at that commit did not set the
option. Google's
[private clusters page][private] (dated 2026-12-18 when first read, and
2026-12-21 when read again) says Private Google Access
is enabled automatically when a cluster is created, unless Shared VPC is
used. So the finding is the scanner reading Terraform, and it may not describe
the running subnetwork. This run cannot say which is right. Check the real
setting on a cluster you create before you accept or act on GCP-0075.

### After step 7: four of the findings fixed

Recorded later, by [labs/10-11-scan-fix.sh][lab-fix], on the same Trivy
0.76.1. In the output, `scan old` and `scan new` are the command of step 6 run
on a copy of the root from commit `9fd08a7` and on a copy of the current one.
The old copy gives step 6's five findings:

<!-- gate: output -->
```
9fd08a7 2026-12-22
GCP-0029 LOW google_compute_subnetwork.lab: VPC flow logs should be enabled for all subnetworks
GCP-0054 LOW google_container_node_pool.primary: Ensure Container-Optimized OS (cos) is used for Kubernetes E
GCP-0059 MEDIUM google_container_cluster.lab: Clusters should be set to private
GCP-0075 LOW google_compute_subnetwork.lab: Google Compute Subnetwork with Private Google Access Disable
GCP-0076 MEDIUM google_compute_subnetwork.lab: Google Compute Subnetwork Logging Disabled
```

These are the lines the change adds to `main.tf` and `gpu.tf`, comments left
out, and the variable that controls flow logs:

<!-- gate: output -->
```
+  private_ip_google_access = true
+  dynamic "log_config" {
+    for_each = var.enable_flow_logs ? [1] : []
+    content {
+      aggregation_interval = "INTERVAL_10_MIN"
+      flow_sampling        = 0.1
+    }
+  }
+    image_type = "COS_CONTAINERD"
+    image_type   = "COS_CONTAINERD" # as in main.tf
variable "enable_flow_logs" {
  type        = bool
  default     = true
```

- **Private Google Access** (GCP-0075) lets a VM with no external IP reach
  Google APIs, and has no effect on a VM that has one ([Private Google
  Access][pga]). The provider argument is optional and computed: left unset,
  Terraform keeps whatever Google has. Setting it makes the file say what runs.
- **The node image** (GCP-0054) is also optional and computed. Google calls
  `cos_containerd` the recommended image ([node images][nodeimg]), and without
  an image type the server picks one ([gcloud reference][npcreate]). The file
  now names it.
- **Flow logs** (GCP-0029 and GCP-0076) keep 10 percent of log entries,
  aggregated over 10 minutes. The provider's defaults are 50 percent and 5
  seconds. Trivy passes any `log_config` block and does not read the rate.

The same scan on the current root leaves one accepted finding, public nodes,
and the run found none with `private_nodes = true`:

<!-- gate: output -->
```
GCP-0059 MEDIUM google_container_cluster.lab: Clusters should be set to private
```

With `enable_flow_logs = false` (deliberate), both logging findings return:

<!-- gate: output -->
```
GCP-0029 LOW google_compute_subnetwork.lab: VPC flow logs should be enabled for all subnetworks
GCP-0059 MEDIUM google_container_cluster.lab: Clusters should be set to private
GCP-0076 MEDIUM google_compute_subnetwork.lab: Google Compute Subnetwork Logging Disabled
```

The suite has two new runs for these settings, and the GPU pool run now checks
its image. All pass against the mock provider:

<!-- gate: output -->
```
Success! 11 passed, 0 failed.
exit=0
```

Flow logs cost money. Google lists VPC Flow Logs at $0.25 per GiB for the
first 10,240 GiB a month ([VPC pricing][vpcprice]) and vended network log
storage at $0.25 per GiB with no free allotment ([Logging pricing][sp]). The
Logging page says the generation charge is waived when the logs go to Cloud
Logging. The VPC page says it applies to every destination. Plan for up to
$0.50 per GiB until your bill shows which: a made-up 10 GiB a month would be
$2.50 to $5.00. The lab's real volume was not measured.

Decide before the subnet exists. In the 6.50.0 provider source, removing
`log_config` from a subnet that already logs is ignored as a difference, so
`enable_flow_logs = false` does not switch the logs off there. That was read,
not run, as was everything about a real subnet or node.

### Part B, step 8: a one-node cluster with no CNI

Part B runs on one kind node, with Cilium in place of the networking kind
would install. The commands below are the script's own, in the order it ran
them. Save this config as `kind-p10-11-c.yaml`. Replace the `hostPath` with the
absolute path to
`full-guide/examples/security-lab/kind/pod-security-admission.yaml` in your
clone.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p10-11-c
networking:
  kubeProxyMode: "none"
  disableDefaultCNI: true
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: /ABSOLUTE/PATH/TO/REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - name: unsafe-no-fsync
                value: "true"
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
```

- The PodSecurity file makes `restricted` the cluster-wide default for
  enforce, audit and warn, so an unlabelled namespace is still restricted.
- `unsafe-no-fsync` stops etcd flushing writes to disk. That is quicker, and a
  crash can corrupt the data. Use it only on a cluster you will delete.
- `kubeProxyMode: "none"` and `disableDefaultCNI: true` leave out kube-proxy
  and kind's default networking. Cilium replaces both in step 9.

```bash
$ kind create cluster --config kind-p10-11-c.yaml --kubeconfig "$KUBECONFIG"
```

<!-- gate: output -->
```
Creating cluster "p10-11-c" ...
Set kubectl context to "kind-p10-11-c"
kubectl context: kind-p10-11-c
```

```bash
$ kubectl get nodes
```

<!-- gate: output -->
```
NAME                     STATUS     ROLES           AGE   VERSION
p10-11-c-control-plane   NotReady   control-plane   4s    v1.37.0
```

The node stays `NotReady` until Cilium runs in step 11, because nothing has
set up Pod networking yet.

### Step 9: Gateway API CRDs, then Cilium

Apply the Gateway API CRDs first. Cilium 1.20 documents v1.6.3 as the bundle
it needs ([prerequisites][cilgw-pre]). The bundle holds ten CRDs, the
`safe-upgrades` admission policy and its binding. The lab checks the file
against SHA-256
`356c2b8e286a964dc20995435659ad1095386329974793af10bbfe3eff977fe5`, the digest
the [release page][gwapi-rel] shows for the asset. The lab reads it from the
page because the release publishes no checksum file.

```bash
$ kubectl apply --server-side -f dl/gwapi.yaml | awk '{print $1}' | sed 's/customresourcedefinition.apiextensions.k8s.io\///' | tr '\n' ' '; echo
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='bundle-version: {.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}{"\n"}'
```

<!-- gate: output -->
```
backendtlspolicies.gateway.networking.k8s.io gatewayclasses.gateway.networking.k8s.io gateways.gateway.networking.k8s.io grpcroutes.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io listenersets.gateway.networking.k8s.io referencegrants.gateway.networking.k8s.io tcproutes.gateway.networking.k8s.io tlsroutes.gateway.networking.k8s.io udproutes.gateway.networking.k8s.io validatingadmissionpolicy.admissionregistration.k8s.io/safe-upgrades.gateway.networking.k8s.io validatingadmissionpolicybinding.admissionregistration.k8s.io/safe-upgrades.gateway.networking.k8s.io 
bundle-version: v1.6.3
```

Print the chart's images before installing it. Each is pinned by digest, and
`sed` shortens the digests here to fit the line.

```bash
$ helm template cilium dl/cilium.tgz --namespace kube-system --set kubeProxyReplacement=true --set gatewayAPI.enabled=true --set hubble.relay.enabled=true --set operator.replicas=1 --set ipam.mode=kubernetes --set k8sServiceHost=p10-11-c-control-plane --set k8sServicePort=6443 | grep -o 'image: "[^"]*"' | sed 's/@sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/@sha256:\1.../' | sort -u
```

<!-- gate: output -->
```
image: "quay.io/cilium/cilium-envoy:v1.39.6-1797429936-be3ad306cce229ce1db92133f22896ce20ebaae8@sha256:1e8c95f83ea8..."
image: "quay.io/cilium/cilium:v1.20.6@sha256:1c74d06a0214..."
image: "quay.io/cilium/hubble-relay:v1.20.6@sha256:7fbe96cdbc36..."
image: "quay.io/cilium/operator-generic:v1.20.6@sha256:f921e4fa5085..."
```

```bash
$ helm install cilium dl/cilium.tgz --namespace kube-system --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes --set kubeProxyReplacement=true --set k8sServiceHost=p10-11-c-control-plane --set k8sServicePort=6443 --set operator.replicas=1 --set gatewayAPI.enabled=true --set hubble.enabled=true --set hubble.relay.enabled=true --set hubble.ui.enabled=false 2>&1 | head -3
```

<!-- gate: output -->
```
NAME: cilium
LAST DEPLOYED: Mon Dec 21 18:06:00 2026
NAMESPACE: kube-system
```

The flags do the following:

- `kubeProxyReplacement=true` gives kube-proxy's job to Cilium.
- `gatewayAPI.enabled=true` turns on the Gateway controller, which drives
  Envoy. `hubble.relay.enabled=true` and `hubble.enabled=true` turn on the
  relay that step 14 reads.
- `k8sServiceHost` and `k8sServicePort` point Cilium at the API server
  directly. The `kubernetes` Service needs a working dataplane, and none is up
  yet.
- `ipam.mode=kubernetes` uses the Pod ranges kind gave the node, and
  `operator.replicas=1` runs one operator for one node.
- `hubble.ui.enabled=false` skips the UI. This lab reads flows from the CLI.
- `image.pullPolicy=IfNotPresent` pulls an image only when the node lacks it.

Cilium goes in `kube-system`, as [02.07][c0207] and [12.10][c1210] do. The
cluster's default Pod Security level exempts that namespace, so no registry
exception is needed.

### Step 10: the Autopilot approximation

The Autopilot approximation runs here, while Cilium's images pull. Its policy,
its binding, the conforming Deployment and the cases 10a to 10j are in
[An approximation on kind](#an-approximation-on-kind-and-what-it-cannot-check),
and this step needs no further commands. The checks are API-only: a server dry
run starts no Pod, so they need no CNI, and that is why the script runs them
while the node is still `NotReady`. The policy's messages are its own, not the
GKE Warden text that the [privileged workloads page][ap-warden6] documents.

### Step 11: Cilium is ready

Four rollouts matter: the agent, the operator, Envoy (`cilium-envoy`, which
carries Gateway traffic) and the Hubble relay. Then the node must be `Ready`
and CoreDNS must roll out.

```bash
kubectl -n kube-system rollout status daemonset/cilium --timeout=600s
kubectl -n kube-system rollout status deployment/cilium-operator --timeout=600s
kubectl -n kube-system rollout status daemonset/cilium-envoy --timeout=600s
kubectl -n kube-system rollout status deployment/hubble-relay --timeout=600s
kubectl wait --for=condition=Ready nodes --all --timeout=300s
kubectl -n kube-system rollout status deployment/coredns --timeout=300s
kubectl -n kube-system get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[0-9a-f]{8,10}-[a-z0-9]{5}//; s/^(cilium|cilium-envoy)-[a-z0-9]{5} /\1 /'
kubectl get gatewayclass
```

<!-- gate: output -->
```
Waiting for daemon set "cilium" rollout to finish: 0 of 1 updated pods are available...
daemon set "cilium" successfully rolled out
deployment "cilium-operator" successfully rolled out
Waiting for daemon set "cilium-envoy" rollout to finish: 0 of 1 updated pods are available...
daemon set "cilium-envoy" successfully rolled out
Waiting for deployment "hubble-relay" rollout to finish: 0 of 1 updated replicas are available...
deployment "hubble-relay" successfully rolled out
node/p10-11-c-control-plane condition met
deployment "coredns" successfully rolled out
cilium-envoy 1/1 Running
cilium 1/1 Running
cilium-operator 1/1 Running
# ...
kube-scheduler-p10-11-c-control-plane 1/1 Running
NAME     CONTROLLER                     ACCEPTED   AGE
cilium   io.cilium/gateway-controller   True       57s

check ok: the cilium GatewayClass is accepted
```

The `cilium` GatewayClass reads `ACCEPTED True`. Ask the agent for its status:

```bash
$ kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -E 'KubeProxyReplacement|Hubble|Cilium:'
```

<!-- gate: output -->
```
# ...
Cilium:                  Ok   1.20.6 (v1.20.6-377d3a6a)
Hubble:                  Ok              Current/Max Flows: 209/4095 (5.10%), Flows/s: 8.70   Metrics: Disabled
```

The skipped first line reads `KubeProxyReplacement: True`. It also prints the
node's addresses, which this text leaves out.

### Step 12: the web namespace

The namespace carries the `restricted` labels, as the [baseline][c0101]
requires.
It has two backends, `catalog` and `ui`, and two clients. `client-ok` carries
the label `access: catalog`; `client-denied` does not.

- `default-deny-ingress` allows no ingress to any Pod in the namespace.
- `catalog-from-clients` lets `access: catalog` Pods reach `catalog` on 8080.
- `backends-from-the-gateway` is a `CiliumNetworkPolicy`. It lets the
  `ingress` entity reach the backends on 8080.

The Gateway needs its own allow. Its traffic comes from Envoy with the
reserved `ingress` identity, not from a Pod label, and Cilium's page says a
default-deny policy affects the Ingress path too ([ingress and network
policy][cil-ingr]). A plain NetworkPolicy has no way to name that identity, so
the lab uses a `CiliumNetworkPolicy` with `fromEntities`. The lab ran only
with this allow in place, and did not run the Gateway without it. The
deny-and-allow pattern is in [02.06][c0206b].

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p10-11-web
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: p10-11-web}
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata: {name: catalog, namespace: p10-11-web, labels: {app: catalog, role: backend}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
      args: ["netexec", "--http-port=8080", "--udp-port=-1"]
      ports: [{name: http, containerPort: 8080}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Pod
metadata: {name: ui, namespace: p10-11-web, labels: {app: ui, role: backend}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
      args: ["netexec", "--http-port=8080", "--udp-port=-1"]
      ports: [{name: http, containerPort: 8080}]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: catalog, namespace: p10-11-web}
spec: {selector: {app: catalog}, ports: [{name: http, port: 80, targetPort: http}]}
---
apiVersion: v1
kind: Service
metadata: {name: ui, namespace: p10-11-web}
spec: {selector: {app: ui}, ports: [{name: http, port: 80, targetPort: http}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client-ok, namespace: p10-11-web, labels: {app: client, access: catalog}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777 # 8.22.0
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Pod
metadata: {name: client-denied, namespace: p10-11-web, labels: {app: client}}
spec:
  serviceAccountName: web
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, runAsGroup: 101, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: curl
      image: curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777 # 8.22.0
      command: ["sleep", "3600"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p10-11-web}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: catalog-from-clients, namespace: p10-11-web}
spec:
  podSelector: {matchLabels: {app: catalog}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {access: catalog}}}]
      ports: [{protocol: TCP, port: 8080}]
```

The lab's `web.yaml` goes on with one more document, the allow for the Gateway,
which follows the `---` line after the NetworkPolicy above. It is a block of its
own here, so the policy sits apart from the Pods:

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: {name: backends-from-the-gateway, namespace: p10-11-web}
spec:
  endpointSelector: {matchLabels: {role: backend}}
  ingress:
    - fromEntities: ["ingress"]
      toPorts: [{ports: [{port: "8080", protocol: TCP}]}]
```

Save both blocks, in that order and separated by a `---` line, as `web.yaml`.

```bash
$ kubectl apply -f web.yaml
kubectl -n p10-11-web wait --for=condition=Ready pod --all --timeout=300s
kubectl -n p10-11-web get pods --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```
namespace/p10-11-web created
serviceaccount/web created
pod/catalog created
pod/ui created
service/catalog created
service/ui created
pod/client-ok created
pod/client-denied created
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/catalog-from-clients created
ciliumnetworkpolicy.cilium.io/backends-from-the-gateway created
pod/catalog condition met
pod/client-denied condition met
pod/client-ok condition met
pod/ui condition met
catalog 1/1 Running
client-denied 1/1 Running
client-ok 1/1 Running
ui 1/1 Running
```

### Step 13: a Gateway and an HTTPRoute

The `CiliumLoadBalancerIPPool` holds `198.51.100.0/29`, from the [RFC
5737][rfc5737] documentation range. kind has no cloud load balancer, so
Cilium's [LB-IPAM][lbipam6] hands out an address from the pool instead. The
Gateway listens on port 80 for `shop.example.test`. The HTTPRoute sends
`/api/catalog` to `catalog`, rewrites the prefix to `/` and adds an `x-route`
header. Other paths go to `ui`.

```yaml
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata: {name: p10-11-pool}
spec:
  blocks:
    - cidr: "198.51.100.0/29"
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: shop, namespace: p10-11-web}
spec:
  gatewayClassName: cilium
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      hostname: shop.example.test
      allowedRoutes: {namespaces: {from: Same}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: shop, namespace: p10-11-web}
spec:
  parentRefs: [{name: shop}]
  hostnames: ["shop.example.test"]
  rules:
    - matches: [{path: {type: PathPrefix, value: /api/catalog}}]
      filters:
        - type: URLRewrite
          urlRewrite: {path: {type: ReplacePrefixMatch, replacePrefixMatch: /}}
        - type: ResponseHeaderModifier
          responseHeaderModifier: {add: [{name: x-route, value: catalog}]}
      backendRefs: [{name: catalog, port: 80}]
    - matches: [{path: {type: PathPrefix, value: /}}]
      backendRefs: [{name: ui, port: 80}]
```

```bash
$ kubectl apply -f gateway.yaml
kubectl -n p10-11-web wait --for=condition=Programmed gateway/shop --timeout=240s
kubectl -n p10-11-web get gateway,httproute
kubectl -n p10-11-web get httproute shop -o jsonpath='route Accepted: {.status.parents[0].conditions[?(@.type=="Accepted")].status}{"\n"}'
kubectl -n p10-11-web get service cilium-gateway-shop
```

<!-- gate: output -->
```
ciliumloadbalancerippool.cilium.io/p10-11-pool created
gateway.gateway.networking.k8s.io/shop created
httproute.gateway.networking.k8s.io/shop created
gateway.gateway.networking.k8s.io/shop condition met
NAME                                     CLASS    ADDRESS        PROGRAMMED   AGE
gateway.gateway.networking.k8s.io/shop   cilium   198.51.100.0   True         1s

NAME                                       HOSTNAMES               AGE
httproute.gateway.networking.k8s.io/shop   ["shop.example.test"]   1s
route Accepted: True
# ...

check ok: the route is accepted by the Gateway

gateway address: 198.51.100.0
```

The Service `cilium-gateway-shop` is a `LoadBalancer` whose `EXTERNAL-IP` is
`198.51.100.0`. Its row also prints a cluster address, so it is left out. The
later requests use `$GW` for that address.

The first request after `Programmed` can fail. The loop retries it up to 30
times, two seconds apart, and stops at the first 200.

```bash
$ for i in $(seq 1 30); do code=$(kubectl -n p10-11-web exec client-ok -- curl -s -o /dev/null -m 3 -w '%{http_code}' -H 'Host: shop.example.test' http://$GW/hostname 2>/dev/null); echo "try $i: HTTP $code"; [ "$code" = 200 ] && break; sleep 2; done
```

<!-- gate: output -->
```
try 1: HTTP 200

check ok: Envoy serves the route after a few tries
```

```bash
$ kubectl -n p10-11-web exec client-ok -- curl -s -m 8 -H 'Host: shop.example.test' http://$GW/api/catalog/hostname; echo
kubectl -n p10-11-web exec client-ok -- curl -s -m 8 -H 'Host: shop.example.test' http://$GW/hostname; echo
kubectl -n p10-11-web exec client-ok -- curl -si -m 8 -H 'Host: shop.example.test' http://$GW/api/catalog/hostname | tr -d '\r' | grep -iE '^(HTTP/|x-route)'
```

<!-- gate: output -->
```
catalog
ui
HTTP/1.1 200 OK
x-route: catalog

check ok: the route reaches catalog, rewrites the prefix and adds the header
```

The next request is deliberate. It names a host the route does not match.

```bash
$ kubectl -n p10-11-web exec client-ok -- curl -s -o /dev/null -m 8 -w 'status %{http_code}\n' -H 'Host: other.example.test' http://$GW/hostname
```

<!-- gate: output -->
```
status 404

check ok: an unnamed host gets 404
```

### Step 14: Hubble

Hubble records the flows Cilium sees. Forward the relay in a second terminal,
as the [Hubble setup][hubble6] page describes:

```bash
kubectl -n kube-system port-forward service/hubble-relay 4245:80
```

```bash
$ hubble status --server localhost:4245 | grep -E 'Healthcheck|Current/Max Flows|Connected Nodes'
```

<!-- gate: output -->
```
Healthcheck (via localhost:4245): Ok
Current/Max Flows: 513/4,095 (12.53%)
Connected Nodes: 1/1
```

```bash
$ kubectl -n p10-11-web exec client-ok -- curl -s -m 8 http://catalog.p10-11-web.svc.cluster.local./hostname; echo
```

<!-- gate: output -->
```
catalog

check ok: a labelled client reaches catalog
```

Now the deliberate action: the unlabelled client. The default deny should drop
its request, and curl should time out. Exit code 28 is curl's timeout.

```bash
$ kubectl -n p10-11-web exec client-denied -- curl -s -m 4 http://catalog.p10-11-web.svc.cluster.local./hostname; echo "curl exit=$?"
```

<!-- gate: output -->
```
command terminated with exit code 28
curl exit=28

check ok: the unlabelled client times out
```

Read what Hubble recorded for port 8080. `HQ` is the script's jq filter. It
prints source, destination, verdict and drop reason for each flow.

```bash
HQ='select(.flow.l4.TCP.destination_port == 8080) | "\(if (.flow.source.pod_name // "") == "" then ((.flow.source.labels // []) | join(",")) else .flow.source.pod_name end) -> \(.flow.destination.pod_name) \(.flow.verdict) \(.flow.drop_reason_desc // "-")"'
$ hubble observe --server localhost:4245 --namespace p10-11-web --last 2000 -o json | jq -r "$HQ" | sort -u
```

<!-- gate: output -->
```
client-denied -> catalog DROPPED POLICY_DENIED
client-ok -> catalog FORWARDED -
client-ok -> ui FORWARDED -
reserved:ingress -> catalog FORWARDED -
reserved:ingress -> ui FORWARDED -

check ok: Hubble shows client-ok forwarded to catalog

check ok: Hubble shows client-denied dropped by policy

check ok: Hubble shows the gateway path to ui forwarded
```

The `reserved:ingress` lines are the Gateway's traffic. Filter on them with
`hubble observe --identity ingress` ([ingress and network policy][cil-ingr2]).

### Step 15: footprint

The footprint is what the [lab header](#lab-header) reports. The node's memory
comes from `docker stats`, and its peak from the sampler's highest reading. The
container working sets come from `crictl`. The cgroup's `memory.peak` is
printed too, but it counts the page cache from unpacking images, so it runs
high.

```bash
$ docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' p10-11-c-control-plane
awk '{if ($1 > m) m = $1} END {printf "highest of %d samples, one every 3 seconds: %.0f MiB\n", NR, m / 1048576}' mem.txt
docker exec p10-11-c-control-plane cat /sys/fs/cgroup/memory.peak | awk '{printf "cgroup memory.peak, which counts the page cache of unpacking images: %.0f MiB\n", $1/1048576}'
docker exec p10-11-c-control-plane crictl stats --output table 2>/dev/null | cut -c1-110
docker exec p10-11-c-control-plane crictl stats -o json 2>/dev/null | jq -r '"containers on the node: \(.stats | length), working set together: \(([.stats[].memory.workingSetBytes.value // "0" | tonumber] | add) / 1048576 | floor) MiB"'
cat /proc/pressure/memory 2>&1
```

<!-- gate: output -->
```
NAME                     MEM USAGE / LIMIT
p10-11-c-control-plane   1.08GiB / 15.61GiB
highest of 27 samples, one every 3 seconds: 1110 MiB
cgroup memory.peak, which counts the page cache of unpacking images: 2920 MiB
# ...
containers on the node: 21, working set together: 824 MiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=394
full avg10=0.00 avg60=0.00 avg300=0.00 total=3

check ok: the node container's sampled memory stayed under 1.8 GiB
```

The sampled peak is 1110 MiB, under the 1.8 GiB the check allows.

### What did not work the first time

The lab took seven runs on a runner, after local work that ended before the
first. Each one changed the lab, and each is described here.

- Before run 1, on a local try: Terraform could not assert the node service
  account at plan time, so that run applies in memory. The API server also
  refused a privileged container with `allowPrivilegeEscalation: false`, by
  its own validation, before any policy ran, so case 10c sets it to true.
- Run 1: stopped at the Gateway API checksum. GitHub's release API answered
  403 to an unauthenticated runner, so the digest now comes from the release
  page.
- Run 2: passed 22 checks and failed one. The Pod Security check looked for
  "violate", and the message says "violates". Two command failures were not
  counted as checks. `kubectl wait` cannot wait on an HTTPRoute's `Accepted`
  condition, which lives under `status.parents`, so the lab reads it with
  `jsonpath`. A `jq` expression also failed on a container with no memory
  figure.
- Run 3: the first request after `Programmed` was refused (curl exit 7),
  because Envoy had not yet received the route. The retry loop in step 13
  handles that.
- Run 4: every check passed, but the first memory sampler read below the end
  value. The sampler was rebuilt.
- Run 5: the cgroup `memory.peak` counted page cache from unpacking images,
  so it was not the working set (2927 MiB in that run).
- Run 6: the sampler now reads memory minus inactive file cache, as `docker
  stats` does. Every check passed.
- Run 7 is the recording. A review found that the dry-run Deployment left out
  the `/tmp` emptyDir and its mount, so the lab's `ap_deploy` now carries both
  and the hostPath cases add to those lists. The transcript also shows the
  `--kubeconfig` flag that the script gives `kind create cluster`. Its summary
  reads `checks failed: 0`.

### Cleanup

The script's trap deletes the kind cluster and the work directory on exit,
whether the run passed or failed, and stops the port-forward and the sampler.
Nothing outside the cluster is created. To remove the cluster by hand, run
`kind delete cluster --name p10-11-c`.

## Cited, not run

No GKE cluster was used in this chapter, so everything below is cited from
Google's documentation or the upstream project, and none of it ran. Page dates
are the "Last updated" line each page shows, as read on 2026-12-21. Pricing
pages show no update date, so their figures are the ones on the page that day.
The exception is what the guide already ran on GKE in 10.02 to 10.06, which
this chapter links and does not repeat.

- **An Autopilot cluster.** Warden's admission messages for the five
  approximated rules, Pod-based billing on a real project, and operation with
  no node pools. The kind policy is an approximation and is labelled one.
  Sources: [Autopilot security][ap-sec] (2026-12-16), [Autopilot
  overview][ap-ov] (2026-12-18), [GKE pricing][gke-pricing] (no page date), and
  for the message shape of the allowlist case [Autopilot privileged
  workloads][ap-priv] (2026-12-16). The lab's message is the policy's own.
- **Release channel changes, maintenance windows, exclusions and node
  upgrades on a cluster.** Sources: [release channels][channels],
  [maintenance windows and exclusions][maint] and [node pool upgrade
  strategies][upg], all dated 2026-12-16.
- **GKE Gateway policy objects and the load balancers they configure.**
  `GCPGatewayPolicy`, `GCPBackendPolicy`, `HealthCheckPolicy` and the `gke-l7`
  classes. Only the class names after `--gateway-api=standard` were observed,
  in 10.04. Only the portable HTTPRoute half ran, on Cilium. Sources: [Gateway
  resources][gwcfg] and [GatewayClass capabilities][gwcap], both dated
  2026-12-17.
- **Dataplane V2 network policy logging.** The `NetworkLogging` object and the
  `policy-action` records in Cloud Logging. Hubble verdicts on kind ran
  instead, and they are a different format from the same Cilium family.
  Sources: [network policy logging][netlog] and [Dataplane V2][dpv2], both
  dated 2026-12-10.
- **Cloud Logging, Cloud Monitoring and Cloud NAT cost on a real project.** The
  worked examples are arithmetic on published rates. Sources: [Cloud Logging
  pricing][logprice] (no page date), [Cloud NAT pricing][natprice] (no page
  date), [logging and monitoring configuration][mon] (2026-12-16) and [about
  logs][logs] (2026-12-16).
- **Backup for GKE.** Backup plans, restores, transformation rules and the
  agent. Velero stays in 08.06 and 14.14. Source: [Backup for GKE
  concepts][bkup] (2026-12-14).
- **Binary Authorization.** Policies, attestations, break-glass and
  `PROJECT_SINGLETON_POLICY_ENFORCE` on a cluster. Only the Terraform setting
  is tested, under the mock. Sources: [overview][baz] (2026-12-15), [policy
  YAML reference][baypol] (2026-12-10), [break-glass][bagl] (2026-12-10) and
  [creating a cluster][bacl] (2026-12-11). Continuous validation's Sigstore
  check is from [its own page][bacv] (2026-12-11).
- **The settings added after step 7 on a real project.** Flow log records,
  volume and charges, turning the logs off on an existing subnet, Private
  Google Access from a private node, and the node image of a created pool.
  Nothing was applied.
- **Applying `examples/gke/terraform`.** The mock provider shows that the
  configuration produces the settings, not that GKE accepts them, and a
  nonsense machine type passed. The root was applied on 2026-09-03 (L1), and
  [examples/gke/README.md][l1] lists what broke. That predates the settings
  added after step 7.
- **A private cluster with Cloud NAT on a real cluster.** Only the
  configuration (`private_cluster_config`, the node pool's `network_config`,
  the router and NAT resources) is tested offline, and Trivy's GCP-0059 clears.
  Sources: [private clusters][priv] (2026-12-21) and [private cluster
  concepts][privc] (2026-12-14).
- **The Part 16 rows with no lab here and no earlier coverage.** State on GCS,
  arm nodes, GitOps bootstrap, security posture and runtime, and multi-cluster
  and DR are marked "waiting" in the mapping table. They wait for Part 16, see
  its [README][p16].

## Background the lab relies on

These four subsections explain things the lab did run: the admission order seen
in steps 10b to 10j, how Cilium served the Gateway, how the mock provider
behaved, and how the lab's Cilium relates to Dataplane V2. They rest on the
cited pages named in each one. They are not part of the cited-only list above.

### The admission order

Admission runs in two passes: mutating admission first, then validating
admission. PodSecurity and the [ValidatingAdmissionPolicy][vap] both belong to
the validating pass. The API server also validates the object's own fields.
In step 10b it refused a Deployment whose container set `privileged: true`
with `allowPrivilegeEscalation: false`, because the two fields contradict.

The order that matters depends on the kind of object:

- For a bare Pod, PodSecurity enforces `restricted`. It refuses the Pod, and
  the policy never runs.
- For a workload resource such as a Deployment, PodSecurity only warns. It
  writes a warning about the pod template, and the policy decides and refuses
  with its own message.
- A workload that holds the baseline passes both layers. A read-only hostPath
  under `/var/log` is admitted with a PodSecurity warning and no denial
  (step 10g).

The two cases are 10c and 10j above. The same privileged container is
refused by the policy when it is in a Deployment, and refused by Pod Security
when it is a bare Pod. Pod Security decides a bare Pod. The policy decides a
workload. A reader who tests only a bare Pod would conclude that Pod Security
alone is enough, and one who tests only a Deployment would never see Pod
Security's refusal. Test both kinds.

### How Cilium serves a Gateway

Cilium 1.20.6 with Gateway API v1.6.3 serves the lab's Gateway. By default
Cilium's Gateway API controller creates a Service of type LoadBalancer
([Cilium Gateway API][cilgw]), and the Gateway shows an address once that
Service has one. In the lab the Service was `cilium-gateway-shop`, and its
address came from a `CiliumLoadBalancerIPPool` through LB-IPAM
([LB-IPAM][lbipam]).

Traffic that reaches that Service is forwarded to Envoy with TPROXY. Cilium
supplies the Envoy configuration, whether Envoy runs inside the agent or as its
own DaemonSet ([Cilium Gateway API][cilgw]). Traffic through the Gateway or
Cilium Ingress carries the reserved `ingress` identity ([Cilium ingress and
network policy][cilingr]). Hubble shows it as `reserved:ingress`, and
`hubble observe --identity ingress` filters on it ([Hubble setup][hubble]).

Cilium's page says a default-deny policy affects the Ingress path, and it
recommends allowing traffic from the `reserved:ingress` identity to the cluster
identities. The lab's `CiliumNetworkPolicy` does that for the backends.

### How terraform test mocks work

A `mock_provider` block replaces the real provider for that test run
([Terraform tests][tftest]). The mock is built from the real provider's schema,
so attributes and types are the real ones. Only computed attributes get
generated values: zero for a number, false for a boolean, and a random
eight-character alphanumeric string for a string ([mocking][tfmock]).

By default Terraform generates that data during apply. During plan the
attribute shows as `(known after apply)`, so a plan-only test never sees what
apply would generate, unless `override_during` changes that
([mocking][tfmock]). That is why the node service account run applies in
memory.

A mock accepts any value that fits the schema. In the lab run a nonsense
machine type still gave 9 passed tests. The mock checks the wiring and the
assertions, not whether Google would accept the value.

### Dataplane V2 and the lab's Cilium

Dataplane V2 is built on eBPF and Cilium. Its agent DaemonSet is `anetd` in
`kube-system`, and it is on by default for new Autopilot clusters
([Dataplane V2][dpv2]). The lab installs upstream Cilium 1.20.6 from its Helm
chart on a kind cluster.

They are the same project family, not the same build. A GKE cluster runs the
build Google ships, and its behaviour is the one Google's page documents. For
example, the page limits clusters that use the CiliumNetworkPolicy CRD to the
zonal limit of 1,000 nodes, while CiliumClusterwideNetworkPolicy scales to
5,000 ([Dataplane V2][dpv2]). The lab saw neither limit.

## Production notes

> **In production:** Start on the Regular channel unless you have a reason not
> to. The default for a new cluster can be older than a version the channel
> already offers, so record the version you chose and why. Rapid is not in the
> GKE SLA. Extended holds a minor version for up to 24 months.

> **In production:** Set one recurring maintenance window, then add dated
> exclusions for freezes, each with an end date. A cluster can have up to 20
> exclusions, and they do not repeat. A "No upgrades" exclusion lasts at most
> 90 days, and Google recommends under 30. Most control plane repairs and
> Compute Engine maintenance still happen during it.

> **In production:** Read the node pool upgrade strategy before each node
> change. Surge is the default, with `maxSurge` 1 and `maxUnavailable` 0. Check
> PodDisruptionBudgets against that strategy first. The page says surge
> respects a budget for up to one hour and then evicts the remaining Pods, so a
> budget that allows no disruption delays the upgrade and then loses.

> **In production:** Price the NAT before you move nodes to private addresses.
> Cloud NAT charges per VM hour (a flat $0.044 per hour above 32 VMs), per GiB
> processed and per external IP hour, and internet egress from the VMs is
> billed on top. The arithmetic is in the worked example and in question 9.

> **In production:** Start with `SYSTEM_COMPONENTS` logging, as the guide's
> root does, and add workload logs on purpose, with exclusion filters to cut
> volume. System logs are required. Workload logs are optional and on by
> default in new clusters.

> **In production:** Keep Gateway policy objects in the same IaC as the Gateway.
> A `GCPBackendPolicy` must sit in its target's namespace. When two target the
> same Service and protocol, the oldest wins, so a second policy added by hand
> does not replace the first.

> **In production:** Start Binary Authorization in `DRYRUN_AUDIT_LOG_ONLY`. Read
> the audit log for the workloads it would block, add the missing attestations,
> then switch to `ENFORCED_BLOCK_AND_AUDIT_LOG`. Break-glass is a Pod label, and
> each use lands in Cloud Audit Logs, so review each one.

> **In production:** Run `terraform test` in CI, and read a pass as "the
> configuration produces these settings", not "GKE accepts them". The guide's
> CI runs `fmt` and `validate` on the GKE root and does not run the suite, so
> these mock tests run only when someone runs them by hand.

## Quick Reference

Secure forms only. Every GKE row is cited, not run.

| Control | Secure form | Source |
|---|---|---|
| Privileged container | `privileged` absent or `false`, with `allowPrivilegeEscalation: false` | [Autopilot security][ap-sec] |
| hostPath | None. If you must read node logs, read-only under `/var/log` | [Autopilot security][ap-sec] |
| Host namespaces | None (`hostNetwork`, `hostPID`, `hostIPC` absent) | [Autopilot security][ap-sec] |
| hostPort | None. Expose the workload through a Service | [Autopilot security][ap-sec] |
| Capabilities | `drop: ["ALL"]`, and no `NET_ADMIN` | [Autopilot security][ap-sec] |
| Release channel | Regular, with the version recorded | [Release channels][channels] |
| No-upgrades exclusion | Scope "No upgrades", under 30 days, with an end date | [Maintenance][maint] |
| Node upgrade | Surge, `maxUnavailable` 0 | [Upgrade strategies][upg] |
| Network policy log | `NetworkLogging` named `default` | [Network policy logging][netlog] |
| Deny lookup | `jsonPayload.disposition="deny"` | [Network policy logging][netlog] |
| Logging | `SYSTEM_COMPONENTS`, then filters | [About logs][logs] |
| Binary Authorization | `DRYRUN_AUDIT_LOG_ONLY` first | [Policy YAML][baypol] |
| Gateway policy | In the Gateway's IaC, in the target's namespace | [Gateway resources][gwcfg] |
| Private Google Access | `private_ip_google_access = true` on the subnet | [Private Google Access][pga] |
| VPC Flow Logs | A `log_config` block, sampled and priced before apply | [Flow logs][flowlogs] |
| Node image | `image_type = "COS_CONTAINERD"` | [Node images][nodeimg] |

The skeleton of a ValidatingAdmissionPolicy rule, as the lab writes it. The
whole policy is in [the
approximation](#an-approximation-on-kind-and-what-it-cannot-check):

```yaml
validations:
  - expression: "variables.ctrs.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || !c.securityContext.privileged)"
    message: "approximation of an Autopilot rule: privileged containers are not allowed"
```

The skeleton of a mock-provider test. The suite as recorded, at commit
`9fd08a7`, is in [step 2](#step-2-the-root-and-its-lock-file):

```hcl
mock_provider "google" {}

run "a_setting_you_depend_on" {
  command = plan

  assert {
    condition     = google_container_cluster.lab.datapath_provider == "ADVANCED_DATAPATH"
    error_message = "the cluster must use Dataplane V2"
  }
}
```

The commands:

```bash
terraform init -input=false -lockfile=readonly && terraform test
trivy config --quiet --skip-check-update --tf-vars private.tfvars --format json .
kubectl get validatingadmissionpolicy NAME -o jsonpath='{.status.typeChecking.expressionWarnings}'
```

Checklist before you trust a GKE setting you read here:

- [ ] The page's date is recent, and you read the page, not this chapter.
- [ ] The setting is in Terraform, and `terraform test` asserts it.
- [ ] A cluster you own has shown it, because a mock cannot.
- [ ] Policy starts in dry run or audit before it enforces.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **A `terraform test` run with a `mock_provider` sets a nonsense machine
   type, and all 9 tests still pass. What does that show, and what does it not
   show?**
    <details><summary>Show answer</summary>

    The mock checks the schema and the wiring. It does not ask the cloud
    whether the value is acceptable, so a value Google would refuse can pass.
    The run shows that the configuration produces the settings the assertions
    name. It does not show that the cluster accepts them, or that quota, IAM or
    an organisation policy allows them.

    </details>

2. **A Deployment and a bare Pod, each with a privileged container, are applied
   to the lab's cluster. Which layer refuses each, and why does the bare Pod
   never reach the policy?**
    <details><summary>Show answer</summary>

    The Deployment gets a PodSecurity warning and is refused by the
    ValidatingAdmissionPolicy. The bare Pod is refused by PodSecurity, which
    enforces `restricted` on Pods, so the policy never runs. A privileged
    container that also sets `allowPrivilegeEscalation: false` is refused
    earlier still, by the API server's own validation. Expect the layer to
    differ by kind, and test both kinds.

    </details>

3. **The Part 16 README records that the Regular channel creates new clusters
   on 1.36.4-gke.2046003 while 1.37.1-gke.1552000 is available. What do you do
   about it?**
    <details><summary>Show answer</summary>

    Treat the default as a starting point, not as the newest version. Choose the
    version on purpose and record it, as the guide's root does with
    `min_master_version`, and read the version that is running. The release
    channels page treats the default version and the auto-upgrade target as two
    different things ([Part 16][p16]).

    </details>

4. **A "No upgrades" exclusion is in place. Name two things it cannot defer.**
    <details><summary>Show answer</summary>

    Control plane repairs and Compute Engine maintenance. The maintenance page
    says most repairs ignore windows and exclusions, and that Compute Engine host
    maintenance is not blocked. The exclusion itself is capped at 90 days.

    </details>

5. **The Gateway's traffic carries the reserved `ingress` identity. Why does
   the lab add a `CiliumNetworkPolicy` with `fromEntities: ["ingress"]` under a
   default-deny policy?**
    <details><summary>Show answer</summary>

    The default-deny policy admits only what an allow names. Envoy's traffic
    arrives with the `ingress` identity, not with a Pod label, and a plain
    NetworkPolicy cannot select that identity. Cilium's page says a default-deny
    policy affects the Ingress path. The lab ran with the allow in place, and
    Hubble showed `reserved:ingress -> ui FORWARDED`. It did not run the Gateway
    without the allow.

    </details>

6. **Hubble shows `DROPPED POLICY_DENIED` for a client in the lab. A GKE cluster
   has network policy logging on. Which record do you search, and what field do
   you filter on?**
    <details><summary>Show answer</summary>

    Hubble shows flows through the relay while they are still in its ring
    buffer. For a stored record on GKE, search the Cloud Logging `policy-action`
    log for `jsonPayload.disposition="deny"`. Records appear only where the
    `NetworkLogging` spec has `log: true`. With `delegate` on, an allow is
    logged only for a policy that carries the `enable-logging` annotation, and
    a deny only in a namespace that carries `enable-deny-logging`, as the
    [policy logging page][netlog] describes.

    </details>

7. **A team says Backup for GKE is just a copy of the manifests. What does a
   Backup for GKE backup hold that a manifests-only copy misses, and what
   must exist before a restore?**
    <details><summary>Show answer</summary>

    The volume backup. A backup holds the configuration from the API server and
    snapshots of the PVCs. The target cluster must already exist and run the
    agent. Velero in [08.06][c0806] is a different tool with its own bucket, and
    either one needs a restore drill before you rely on it.

    </details>

8. **Binary Authorization starts in `DRYRUN_AUDIT_LOG_ONLY`. Why not enforce on
   day one?**
    <details><summary>Show answer</summary>

    Enforcement blocks deploys that lack an attestation. Dry run logs the same
    decisions without blocking, so you find the gaps while nothing is broken.
    Break-glass is audited, so an emergency bypass still leaves a trail, and
    each use is a finding to review.

    </details>

9. **A cluster has 6 private nodes for a 730-hour month, moves 200 GiB through
   NAT and has 1 external IP. Using the prices on Google's page, what do the
   NAT charges come to that month?**
    <details><summary>Show answer</summary>

    VM hours: 6 x 730 x $0.0014 = $6.13. Processing: 200 x $0.045 = $9.00.
    External IP: 1 x 730 x $0.005 = $3.65. The total is $18.78, and the part
    that does not depend on traffic is $9.78. This is arithmetic on the
    page's prices as read on 2026-12-21, not a measured bill. It covers NAT
    charges only. Internet egress from the nodes is billed separately and is not
    in it.

    </details>

10. **How many "No upgrades" exclusions may a cluster have, and what must they
    leave?**
    <details><summary>Show answer</summary>

    At most three. Together they must leave at least 48 hours of maintenance
    availability in a 92-day rolling window.

    </details>

## Further reading

Checked 2026-12-21. The Google pages are listed with their dates under
[Cited, not run](#cited-not-run).

- Brikman, *Terraform: Up and Running*, 3rd edition (O'Reilly, 2022), for the
  state, module and plan/apply model this chapter assumes. It predates
  `terraform test`, so use the Terraform pages below for that.
- [Terraform tests][tftest] and [test mocking][tfmock].
- [Cilium Gateway API][cilgw], [Hubble setup][hubble] and
  [Cilium ingress and network policy][cilingr].
- [ValidatingAdmissionPolicy][vap], stable since Kubernetes 1.30.
- [VPC Flow Logs][flowlogs] (2026-12-21), [Private Google Access][pga]
  (2026-12-10) and [node images][nodeimg] (2026-12-16), read on 2026-12-23
  with the two pricing pages above.
- Part 10, [10.01](01-managed-kubernetes-model.md) to
  [10.07](07-iac-scanning-and-cloud-iam-guardrails.md).
- Part 05, [05.07](../05-security/07-admission-control-and-policy-as-code.md).
- Part 14,
  [14.14](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) and
  [14.15](../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md).

[10.01]: ../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md
[10.02]: ../10-cloud-and-managed-kubernetes/02-provisioning-and-iac.md
[10.03]: ../10-cloud-and-managed-kubernetes/03-cloud-identity.md
[10.04]: ../10-cloud-and-managed-kubernetes/04-cloud-networking-and-load-balancing.md
[10.05]: ../10-cloud-and-managed-kubernetes/05-cloud-storage-and-data.md
[10.06]: ../10-cloud-and-managed-kubernetes/06-node-autoscaling-cost-multicloud.md
[10.07]: ../10-cloud-and-managed-kubernetes/07-iac-scanning-and-cloud-iam-guardrails.md
[05.02]: ../05-security/02-pod-security.md
[05.03]: ../05-security/03-supply-chain.md
[05.07]: ../05-security/07-admission-control-and-policy-as-code.md
[05.08]: ../05-security/08-audit-detection-and-incident-response.md
[02.05]: ../02-networking/05-gateway-api.md
[02.06]: ../02-networking/06-network-policies.md
[02.08]: ../02-networking/08-grpc-streaming-and-gateway-resilience.md
[08.01]: ../08-day-2-operations/01-cluster-lifecycle.md
[08.06]: ../08-day-2-operations/06-restore-drills-and-cluster-migration.md
[11.06]: ../11-advanced-production-patterns/06-multi-cluster-and-fleet.md
[14.01]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[14.02]: ../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md
[14.03]: ../14-eks-in-production-a-to-z/03-eks-addon-management.md
[14.04]: ../14-eks-in-production-a-to-z/04-storage-classes-and-ebs.md
[14.05]: ../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md
[14.06]: ../14-eks-in-production-a-to-z/06-cost-guardrails.md
[14.07]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[14.08]: ../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md
[14.09]: ../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md
[14.10]: ../14-eks-in-production-a-to-z/10-gitops-bootstrap-fresh-cluster.md
[14.11]: ../14-eks-in-production-a-to-z/11-multi-region-active-active-cloud.md
[14.12]: ../14-eks-in-production-a-to-z/12-supply-chain-security.md
[14.13]: ../14-eks-in-production-a-to-z/13-runtime-defense-and-container-security.md
[14.14]: ../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md
[14.15]: ../14-eks-in-production-a-to-z/15-cilium-ebpf-on-eks.md
[14.17]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[15.03]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[19.07]: ../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md
[p16]: ../16-gke-in-production-a-to-z/README.md
[l1]: ../examples/gke/README.md
[lab]: ../examples/security-lab/labs/10-11.sh
[ov]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-overview
[sec]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security
[strat]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-pool-upgrade-strategies
[warden]: https://docs.cloud.google.com/kubernetes-engine/docs/troubleshooting/autopilot-privileged-workloads
[price]: https://cloud.google.com/kubernetes-engine/pricing
[vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[c10-01]: 01-managed-kubernetes-model.md
[c19-07]: ../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md
[c08-01]: ../08-day-2-operations/01-cluster-lifecycle.md
[c14-02]: ../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md
[c14-05]: ../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md
[c14-08]: ../14-eks-in-production-a-to-z/08-vpc-endpoints-and-egress.md
[c16]: ../16-gke-in-production-a-to-z/README.md
[rc]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/release-channels
[mw]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/maintenance-windows-and-exclusions
[nps]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-pool-upgrade-strategies
[tfc]: https://registry.terraform.io/providers/hashicorp/google/6.50.0/docs/resources/container_cluster
[tfnat]: https://registry.terraform.io/providers/hashicorp/google/6.50.0/docs/resources/compute_router_nat
[pc]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/private-clusters
[pcc]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/private-cluster-concept
[natp]: https://docs.cloud.google.com/nat/pricing
[sp]: https://cloud.google.com/stackdriver/pricing
[clm]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/config-logging-monitoring
[al]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-logs
[c0502]: ../02-networking/05-gateway-api.md
[c0507]: ../05-security/07-admission-control-and-policy-as-code.md
[c0806]: ../08-day-2-operations/06-restore-drills-and-cluster-migration.md
[c1414]: ../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md
[c1503]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[gke-gw]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-gateway-resources
[gke-gw-cls]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/gatewayclass-capabilities
[cilium-gw]: https://docs.cilium.io/en/v1.20/network/servicemesh/gateway-api/gateway-api/
[gwapi-163]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.6.3
[dpv2]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dataplane-v2
[npl]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy-logging
[logprice]: https://cloud.google.com/stackdriver/pricing
[hubble]: https://docs.cilium.io/en/v1.20/observability/hubble/setup/
[bfg]: https://docs.cloud.google.com/kubernetes-engine/docs/add-on/backup-for-gke/concepts/backup-for-gke
[ba]: https://docs.cloud.google.com/binary-authorization/docs/overview
[bacl]: https://docs.cloud.google.com/binary-authorization/docs/creating-cluster
[bayaml]: https://docs.cloud.google.com/binary-authorization/docs/policy-yaml-reference
[bg]: https://docs.cloud.google.com/binary-authorization/docs/using-breakglass
[bacv]: https://docs.cloud.google.com/binary-authorization/docs/cv-sigstore-check
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50863842721
[suite]: ../examples/gke/terraform/tests/gke.tftest.hcl
[lab-fix]: ../examples/security-lab/labs/10-11-scan-fix.sh
[run-fix]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51213035378
[run-again]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51210289620
[pga]: https://docs.cloud.google.com/vpc/docs/private-google-access
[flowlogs]: https://docs.cloud.google.com/vpc/docs/flow-logs
[nodeimg]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-images
[npcreate]: https://docs.cloud.google.com/sdk/gcloud/reference/container/node-pools/create
[vpcprice]: https://cloud.google.com/vpc/pricing
[tftest]: https://developer.hashicorp.com/terraform/language/tests
[p10-07-p3]: 07-iac-scanning-and-cloud-iam-guardrails.md#part-3-terraform-test-with-a-mock-provider
[private]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/private-clusters
[cilgw-pre]: https://docs.cilium.io/en/v1.20/network/servicemesh/gateway-api/gateway-api/
[gwapi-rel]: https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.6.3
[c0207]: ../02-networking/07-service-data-path.md
[c1210]: ../12-kubernetes-for-machine-learning/10-securing-agents-and-mcp-servers.md
[ap-warden6]: https://docs.cloud.google.com/kubernetes-engine/docs/troubleshooting/autopilot-privileged-workloads
[c0101]: ../01-core-workloads/01-pods.md
[cil-ingr]: https://docs.cilium.io/en/v1.20/network/servicemesh/ingress-and-network-policy/
[c0206b]: ../02-networking/06-network-policies.md
[rfc5737]: https://www.rfc-editor.org/rfc/rfc5737
[lbipam6]: https://docs.cilium.io/en/v1.20/network/lb-ipam/
[hubble6]: https://docs.cilium.io/en/v1.20/observability/hubble/setup/
[cil-ingr2]: https://docs.cilium.io/en/v1.20/network/servicemesh/ingress-and-network-policy/
[ap-sec]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security
[ap-priv]: https://docs.cloud.google.com/kubernetes-engine/docs/troubleshooting/autopilot-privileged-workloads
[ap-ov]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-overview
[gke-pricing]: https://cloud.google.com/kubernetes-engine/pricing
[channels]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/release-channels
[maint]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/maintenance-windows-and-exclusions
[upg]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/node-pool-upgrade-strategies
[gwcap]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/gatewayclass-capabilities
[gwcfg]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-gateway-resources
[netlog]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/network-policy-logging
[logs]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-logs
[mon]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/config-logging-monitoring
[natprice]: https://docs.cloud.google.com/nat/pricing
[priv]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/private-clusters
[privc]: https://docs.cloud.google.com/kubernetes-engine/docs/concepts/private-cluster-concept
[bkup]: https://docs.cloud.google.com/kubernetes-engine/docs/add-on/backup-for-gke/concepts/backup-for-gke
[baz]: https://docs.cloud.google.com/binary-authorization/docs/overview
[baypol]: https://docs.cloud.google.com/binary-authorization/docs/policy-yaml-reference
[bagl]: https://docs.cloud.google.com/binary-authorization/docs/using-breakglass
[tfmock]: https://developer.hashicorp.com/terraform/language/tests/mocking
[cilgw]: https://docs.cilium.io/en/v1.20/network/servicemesh/gateway-api/gateway-api/
[cilingr]: https://docs.cilium.io/en/v1.20/network/servicemesh/ingress-and-network-policy/
[lbipam]: https://docs.cilium.io/en/v1.20/network/lb-ipam/
