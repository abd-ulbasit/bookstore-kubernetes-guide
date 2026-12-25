# 03: Troubleshooting playbook

> A **systematic method** (observe → isolate → hypothesize → test → fix;
> `describe` → events → logs → `kubectl debug`) and a **decision tree per
> symptom**: `Pending`, `ImagePullBackOff`, `CrashLoopBackOff`, `OOMKilled`,
> `Evicted`, `CreateContainerConfigError`, readiness-fail / no Endpoints, DNS
> failures, NetworkPolicy block, PSA rejection. The centerpiece is **debugging
> the Bookstore's distroless containers without weakening the controls that
> protect them**: `kubectl debug` ephemeral containers, the `--profile` choices,
> what a `restricted` namespace admits, and why `kubectl exec catalog -- sh`
> *cannot* work (distroless: no shell). The hands-on induces three failures in
> the live Bookstore **without editing any canonical manifest**, diagnoses each
> with the method, and **reverts each** so the cluster returns to known-good.

**Estimated time:** ~30 min read · ~90 min hands-on, plus about 15 min for
the node-health steps under "Node-level debugging"

**Lab tier:** A (kind). Run this chapter's commands only against a kind cluster you own.

**Prerequisites:** [Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md): probes and lifecycle as the failure signal · [Part 06 ch.01](../06-production-readiness/01-observability-metrics.md): alerts are the trigger, and this chapter is the response · [Part 02 ch.06](../02-networking/06-network-policies.md): NetworkPolicy is one symptom in the decision tree

**You'll know after this:**

- run the observe → isolate → hypothesize → test → fix loop on a live failure
- read events, logs and `describe` output to diagnose Pending / ImagePullBackOff
  / CrashLoopBackOff / OOMKilled
- use `kubectl debug` ephemeral containers against distroless images without
  relaxing the namespace
- diagnose readiness-fail, NetworkPolicy block, PSA rejection and DNS failure
  separately
- explain what node-level debugging grants, and where it may run
- induce three Bookstore failures, fix each with the method, and revert to
  known-good
- run node-problem-detector in its own namespace, relaxed only as far as it
  needs, and read its conditions and events
- walk a NotReady node from Unknown to eviction and back to Ready

<!-- tags: day-2, troubleshooting, postmortem, observability -->

## Why this exists

Every prior part *built* the Bookstore correctly. Production is mostly the
opposite activity: something that *was* working isn't, an alert fired
([Part 06 ch.01](../06-production-readiness/01-observability-metrics.md)), and
you have minutes to find out why across Pods, Services, config, network policy,
and admission. The reflex, "tail the logs" or "`kubectl exec` in and poke",
fails in exactly this codebase: **`catalog`, `orders`, and `payments-worker`
are distroless `gcr.io/distroless/static:nonroot` images
([Part 00 ch.02](../00-foundations/02-containers-and-images.md)) with no shell,
no `ps`, no `curl`**. `kubectl exec catalog -- sh` returns
`exec: "sh": executable file not found`. The correct tool is `kubectl debug`,
and the `bookstore` namespace's PSA-`restricted` enforcement constrains *that*
too.

Two failure modes make this its own chapter:

1. **No method → flailing.** Without a fixed sequence (events before logs,
   `describe` before guesses, isolate before fix) an incident becomes random
   `kubectl` commands. A **decision tree per symptom** turns "it's broken" into
   a short, deterministic path to the cause.
2. **The wrong debug tool for the workload.** `kubectl exec … sh` is muscle
   memory and it *fails on the Bookstore's own services*. The right answer,
   `kubectl debug` with an **ephemeral container** that shares the target's
   process and network namespaces, is a distinct skill. It is also the place
   where a shortcut can quietly weaken a control, which the second half of this
   chapter covers.

This is the operator's playbook: a method, a per-symptom tree, the *correct*
distroless debugging, and a hands-on that breaks the live app safely and puts
it back. The references are *Production Kubernetes* (Observability) and Lukša's
debugging material; `kubectl debug` is cited from the official docs.

## Mental model

**Triage is a fixed pipeline; the symptom selects the branch; `kubectl debug`
is how you get a shell when the container has none.**

- **One method, always the same order.** **Observe** (what is the symptom:
  `kubectl get` phase/status) → **isolate** (which object/layer: Pod? Service?
  config? network? admission?) → **hypothesize** (what would produce *this*
  symptom) → **test** (one cheap check that confirms or refutes) → **fix** (the
  smallest change) → **verify** (the symptom is gone, nothing else broke).
  Skipping "isolate" is how you spend an hour on the wrong layer.
- **`describe` → events → logs → debug, in that order.** `kubectl describe`
  (and its **Events**) explains *scheduling/lifecycle* failures (Pending,
  ImagePull, config errors) before any log exists. `kubectl logs
  --previous` explains *in-container* failures (CrashLoop, bad config the app
  rejected). `kubectl debug` is the **last** resort, for when you need a shell,
  tools, or the process/network view the container itself can't give you.
- **The symptom is the index into the tree.** `Pending` ≠ `CrashLoopBackOff` ≠
  `ImagePullBackOff`. Each has a *small, specific* set of causes and a
  *deterministic* check order. You don't "debug Kubernetes"; you follow the
  branch the Pod's status names.
- **Distroless changes the debug primitive, not the method.** `catalog` has no
  shell, so the step "get a shell to look around" becomes **`kubectl debug -it
  <POD> --image=<TOOLING> --target=<CTR>`**: an *ephemeral container* injected
  into the running Pod, sharing its process and network namespaces, with tools
  the distroless image lacks. The method is unchanged; only the tool that
  realises "look inside" differs.
- **PSA-`restricted` constrains the debugger too.** An ephemeral container
  joins the *target Pod's* namespace, so in `bookstore` it must satisfy
  `restricted` as well ([Part 05 ch.02](../05-security/02-pod-security.md)).
  The restricted table requires `allowPrivilegeEscalation: false`, a
  `capabilities.drop` of `ALL`, a seccomp profile of `RuntimeDefault` or
  `Localhost`, and a non-root user, and it applies all of that to ephemeral
  containers too. Upstream documents `--profile=restricted` as compatible with
  that standard. Admission still judges the container that actually results, so
  check it rather than trusting the profile name.
- **The Pod supplies part of the answer.** The catalog Pod sets
  `runAsNonRoot: true` and `runAsUser: 65532` at pod level
  ([the baseline, field by field](../01-core-workloads/01-pods.md#baseline)).
  A container that sets no UID of its own inherits the pod-level UID
  ([Kubernetes security context](https://kubernetes.io/docs/tasks/configure-pod-container/security-context/)),
  so a debug container in the catalog Pod runs as 65532 even when its image,
  here busybox, runs as root. Where a Pod has no pod-level `runAsUser`, the debug
  container needs its own non-zero `runAsUser`, set with `--custom` (section 2).

The trap to internalise: **`kubectl exec catalog -- sh` is the wrong reflex in
this codebase and it will waste your first two minutes.** The Bookstore's Go
services are distroless on purpose (tiny attack surface, fewer CVEs,
[Part 00 ch.02](../00-foundations/02-containers-and-images.md)). The cost is
paid back *here*, in knowing the debug primitive that actually works on them,
and in not reaching for a weaker namespace when the primitive is refused.

## Threats and controls

Debugging adds four threats on top of the failure itself. Each row names the
control this chapter teaches and where the topic goes deeper.

| Threat | Control in this chapter | Deeper |
|---|---|---|
| Relaxing the namespace's Pod Security level to get a debug step through | Never relax `bookstore`. Debug under `restricted` with a restricted-shaped container, or copy the Pod inside the same namespace | [Part 05 ch.02](../05-security/02-pod-security.md) |
| A debug container that runs as root, keeps capabilities or joins host namespaces | Restricted profile and the Pod's inherited UID; other profiles are for namespaces that register them | section 2 below |
| A same-UID debug container reads the target's environment, which holds `DB_DSN` | `--target` shares the process view, so the debug container can read the target's environment. Only on-call gets `pods/ephemeralcontainers`, and each session is audited. Section 3 shows the read | section 3 below |
| `pods/exec` and `pods/ephemeralcontainers` as hidden privilege | Grant both by RBAC to on-call only, and check that the workload's ServiceAccount has neither (section 2) | [Part 05 ch.01](../05-security/01-authn-authz-rbac.md); [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md) (audit) |

Node-level debugging has its own threats: a Pod that reaches the host itself,
and a Pod that reads the node's kernel log and so runs privileged. Both are
covered in the section on node-level debugging below.

## Diagrams

### Diagram A: the master troubleshooting decision tree (Mermaid)

Symptom → check → cause → fix. Every branch is exercised in the Hands-on or
cited from its Production notes.

```mermaid
flowchart TD
    start["Alert / 'it's broken'<br/>kubectl get pods -n bookstore"]
    start --> phase{"Pod status?"}

    phase -->|Pending| pend["kubectl describe pod → Events"]
    pend --> pendc{"Why unschedulable?"}
    pendc -->|Insufficient cpu/mem| f1["lower requests / scale node /<br/>check ResourceQuota (Part 04/05)"]
    pendc -->|no node matches<br/>affinity/taint| f2["fix nodeSelector/affinity/<br/>toleration (Part 04)"]
    pendc -->|PVC unbound /<br/>WaitForFirstConsumer| f3["check PVC/StorageClass<br/>(Part 03 ch.04)"]
    pendc -->|"violates PodSecurity restricted"| f4["fix securityContext<br/>(Part 05 ch.02)"]

    phase -->|ImagePullBackOff| ipb["describe → Events: image ref"]
    ipb --> ipbc{"Cause?"}
    ipbc -->|typo / wrong tag| f5["fix image: ; kubectl set image"]
    ipbc -->|"not kind-loaded"| f6["kind load docker-image"]
    ipbc -->|private registry| f7["imagePullSecrets / IRSA"]

    phase -->|CrashLoopBackOff| clb["kubectl logs --previous"]
    clb --> clbc{"Why exiting?"}
    clbc -->|bad/missing config| f8["fix ConfigMap/Secret/env"]
    clbc -->|dependency down| f9["check the dep (DB/redis/mq)"]
    clbc -->|OOM exit 137| f10["→ OOMKilled branch"]

    phase -->|"Running, not Ready"| nr["describe → readiness probe<br/>+ kubectl get endpoints"]
    nr --> nrc{"Cause?"}
    nrc -->|probe path/port wrong| f11["fix readinessProbe"]
    nrc -->|"Endpoints empty:<br/>selector ≠ labels"| f12["align Service selector /<br/>pod labels (Part 02 ch.02)"]
    nrc -->|NetworkPolicy blocks probe/dep| f13["add the allow<br/>(Part 02 ch.06)"]

    phase -->|"OOMKilled / Evicted /<br/>CreateContainerConfigError"| other["describe → Reason"]
    other --> otherc{"Which?"}
    otherc -->|OOMKilled 137| f14["limit < working set:<br/>raise mem limit (Part 01 ch.03)"]
    otherc -->|Evicted| f15["node pressure: capacity /<br/>requests (Part 06 ch.06)"]
    otherc -->|"CreateContainerConfigError"| f16["missing ConfigMap/Secret KEY"]

    note["Need a shell/tools/process view?<br/>distroless catalog/orders → NOT exec sh<br/>kubectl debug --profile=restricted"]
    clb -.-> note
    nr -.-> note
```

### Diagram B: per-symptom quick table (ASCII)

```
 SYMPTOM → FIRST CHECK → LIKELY CAUSE → FIX  (xref = where it's taught) ──────

 STATUS / Reason            FIRST COMMAND                 LIKELY CAUSE → FIX
 ───────────────────────────────────────────────────────────────────────────
 Pending                    describe pod → Events         no fit: resources/
                                                          quota/affinity/taint/
                                                          PVC/PSA → fix that
                                                          (Part 04/05/03)
 ImagePullBackOff /          describe → Events (image)     bad tag | not
   ErrImagePull                                            kind-loaded | private
                                                          → fix ref / kind load
 CrashLoopBackOff            logs --previous               bad config | dep down
                                                          | OOM → fix cause
 OOMKilled (exit 137)        describe → Last State         limit < working set
                                                          → raise mem limit
                                                          (Part 01 ch.03)
 Evicted                     describe node → Conditions    node mem/disk
                                                          pressure → capacity/
                                                          requests (P06 ch.06)
 CreateContainerConfigError  describe → Events             missing ConfigMap/
                                                          Secret KEY → add key
 Running, 0/1 READY          describe → Readiness +        probe wrong | no
                             get endpoints <SVC>           Endpoints (selector
                                                          ≠ labels) → align
                                                          (Part 02 ch.02)
 No Endpoints                get endpoints; get pods       Service selector ≠
                             --show-labels                 pod labels → fix
 DNS failure (name lookup)   debug → nslookup; check       CoreDNS down |
                             ndots/resolv.conf             egress-DNS denied
                                                          (Part 02 ch.03/06)
 Conn refused/timeout to dep debug → nc; get netpol        NetworkPolicy missing
                                                          an allow (BOTH ends)
                                                          (Part 02 ch.06)
 "violates PodSecurity        the apply/admission error    securityContext not
   restricted"                itself                       restricted → fix
                                                          (Part 05 ch.02)

 NEED A SHELL on catalog/orders/payments-worker (DISTROLESS, no shell)?
   ✗ kubectl exec catalog -- sh        → "sh: not found"  (WRONG reflex)
   ✓ kubectl debug -n bookstore <POD> --image=<DBG> --profile=restricted \
       --target=catalog -c debug -- sleep 3600     (ephemeral container)
   ✓ kubectl exec -it -n bookstore <POD> -c debug -- sh
   ✓ kubectl debug -n bookstore <POD> --copy-to=<COPY-NAME> --set-image=catalog=<DBG>
       --profile=restricted                        (debug a COPY, same namespace)
   ✓ kubectl debug node/<NODE> -n node-debug --profile=sysadmin
       (registered privileged namespace only; see "Node-level debugging")
```

## Hands-on with the Bookstore

**Assumed working directory: the guide repo root (`full-guide/`).** This
chapter adds no manifests to `examples/bookstore/raw-manifests/`. It induces
failures in the live Bookstore with `kubectl set image`, `kubectl patch` and
`kubectl set env`, diagnoses each with the method, and reverts each one.

> **Discipline note (read this first).** Every induced failure below is applied
> with an *imperative* command, and every one shows its **exact revert**. No
> file under `examples/bookstore/` is modified. After the chapter the Bookstore
> is the canonical app again, checked by a final `kubectl rollout status`.

> **About the output.** Each output block is from a lab run of this chapter's
> steps, on a kind cluster whose name differs from `bookstore`. The node name in
> the output is the lab's. The lab ran in its own namespace, so the commands
> below use the reader's names and the output does not. A line that names the
> lab namespace is left out of its block, and a line that reads `# ...` marks
> each gap. Pod name suffixes differ on every run. The transcript is committed
> at `full-guide/examples/security-lab/evidence/08-03.txt`.

> **About the node-health steps.** The node-health material under "Node-level
> debugging" was recorded later than the rest of this chapter. The script
> `full-guide/examples/security-lab/labs/08-03-nodes.sh` ran its steps 11a to
> 11m on a GitHub Actions runner, on a three-node kind cluster that the script
> builds for itself. The final run, the fifth, is
> <https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48729837918>.
> It used kind v0.33.0, kubectl v1.37.2, Kubernetes v1.37.0 for the node image,
> and node-problem-detector v1.37.0. The lab is tier A (kind). Run it only
> against a cluster you own. These steps are not part of the 90-minute
> hands-on, so add about 15 minutes to the estimate. The script itself ran for
> a few minutes on the runner.
>
> The first two runs failed. With the host's default inotify instance limit
> of 128, a restarted kubelet exited with "too many open files" and the node
> stayed NotReady, and Pods on the workers could not reach the API server.
> The kind known issue "Pod errors due to too many open files" names the cause.
> The script now raises `fs.inotify.max_user_instances` to 512 and
> `fs.inotify.max_user_watches` to 524288 when they are lower, through a short
> privileged container. That changes the host until its next reboot. The lab's
> namespaces are `p08-03-nodes` and `p08-03-npd`, and the script deletes them
> and the cluster at the end. The commands in the node-health steps name those
> namespaces, so their output does too.

**Start here directly.** From the repository root, `make lab-start CH=08.03`
brings a local kind cluster to step 1, with step 0 done
([how it works](../examples/labs/README.md)). It covers steps 1 to 6.

### 0. Prerequisites: a cluster you own and the catalog's dependencies

Create a kind cluster you own (tier A; run this only against a cluster you own),
build the catalog image, and load it:

```sh
kind delete cluster --name bookstore 2>/dev/null || true
kind create cluster --name bookstore
cd examples/bookstore/app
docker build -t bookstore/catalog:dev ./catalog
cd ../../..
kind load docker-image bookstore/catalog:dev --name bookstore
```

Apply what the catalog needs to become Ready: its ServiceAccount and config,
its database credentials, the Redis cache and Postgres, and the migration Job
that creates the `books` schema. The catalog's readiness probe pings both
Postgres and Redis (`handleReadyz` in `app/catalog/main.go`), so both must be up
before `catalog` can be Ready:

```sh
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml   # cluster-scoped; skip if present
kubectl apply -f examples/bookstore/raw-manifests/12-redis.yaml
kubectl apply -f examples/bookstore/raw-manifests/20-postgres-statefulset.yaml
kubectl apply -f examples/bookstore/raw-manifests/40-services.yaml
kubectl rollout status statefulset/postgres -n bookstore --timeout=420s
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=180s
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl rollout status deployment/catalog -n bookstore --timeout=180s
kubectl get pods -n bookstore   # catalog and redis Ready, postgres Ready
```

Two timing notes. Postgres can take several minutes to accept connections on a
small or busy host: its startup probe allows 60 attempts at 5-second intervals
(`failureThreshold: 60` in `20-postgres-statefulset.yaml`), so the rollout wait
is longer than the others. And the migration Job has a 120-second
`activeDeadlineSeconds` (`21-db-migrate-job.yaml`), so wait for Postgres before
you apply it. The remaining Bookstore services (storefront, orders,
payments-worker, RabbitMQ) are not needed for these failures, so this chapter
does not apply them.

The `bookstore` namespace is labelled `pod-security.kubernetes.io/enforce:
restricted` in `00-namespace.yaml`. Every workload above passes that label. The
rollout of the catalog and its listing in the lab looked like this:

<!-- gate: output -->
```text
deployment.apps/catalog created
# ...
Waiting for deployment "catalog" rollout to finish: 0 of 3 updated replicas are available...
Waiting for deployment "catalog" rollout to finish: 1 of 3 updated replicas are available...
Waiting for deployment "catalog" rollout to finish: 2 of 3 updated replicas are available...
deployment "catalog" successfully rolled out
# ...
NAME                       READY   STATUS      RESTARTS   AGE
catalog-75d4db6d88-5fl4x   1/1     Running     0          7s
catalog-75d4db6d88-7dfb9   1/1     Running     0          7s
catalog-75d4db6d88-hw7w4   1/1     Running     0          7s
db-migrate-h4c2p           0/1     Completed   0          20s
postgres-0                 1/1     Running     0          49s
redis-574bb544f-8dzlq      1/1     Running     0          49s
```

### 1. The distroless reality check

Before inducing anything, prove *why* the rest of the chapter uses `kubectl
debug`:

```sh
kubectl exec -n bookstore deploy/catalog -- sh
kubectl exec -n bookstore statefulset/postgres -- sh -c 'echo postgres has a shell'
```

The lab ran the same two commands and printed:

<!-- gate: output -->
```text
error: Internal error occurred: Internal error occurred: error executing command in container: failed to exec in container: failed to start exec "ccc6268df62cdfbb627438b7b2ab53ba88831f0de085435efb8e4b10e12933ab": OCI runtime exec failed: exec failed: unable to start container process: exec: "sh": executable file not found in $PATH
# ...
postgres has a shell
```

`catalog` is distroless (`gcr.io/distroless/static:nonroot`, Part 00 ch.02): it
has no shell, no coreutils and no package manager, so `exec ... sh` cannot run
there. The official postgres image is not distroless, so `exec sh` works on it.
The Bookstore is mixed, so know which container is which.

The primitive that works on the distroless services is an **ephemeral
container**. It needs a tool image, and the tool image must run as a non-root
user under the restricted rules. This chapter uses busybox, pinned by digest.
Check the digest against the registry before you rely on it:

```sh
DBG='busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662'
POD=$(kubectl get pod -n bookstore -l app=catalog -o jsonpath='{.items[0].metadata.name}')
kubectl debug -n bookstore "$POD" --image="$DBG" --profile=restricted \
  -c debug --target=catalog -- sleep 600
# exec fails until the new container runs, so wait for it
kubectl wait pod/"$POD" -n bookstore --timeout=60s \
  --for=jsonpath='{.status.ephemeralContainerStatuses[?(@.name=="debug")].state.running.startedAt}'
kubectl exec -it -n bookstore "$POD" -c debug -- sh
```

Inside the shell, busybox ships the applets: `wget -qO-
http://localhost:8080/healthz` (the debug container shares the Pod's network
namespace, so `localhost` is the catalog), `nslookup postgres` and
`nc -vz postgres 5432`, and `ps` (the process namespace is shared, so the
catalog is PID 1). `--target=catalog` joins the catalog's process namespace.
Exit the shell. The ephemeral container stays in the Pod's spec until the Pod is
replaced, because ephemeral containers cannot be removed:

```sh
kubectl get pod -n bookstore "$POD" \
  -o jsonpath='{range .spec.ephemeralContainers[*]}{.name}{"\n"}{end}'
```

### 2. Debug profiles and what a restricted namespace admits

`kubectl debug --profile` selects a preset security shape for the debug
container. The `kubectl debug --help` output for kubectl 1.37.2 lists five
profiles and gives `general` as the default. The upstream page describes a
sixth, `legacy`, as the profile used when `--profile` is omitted, and calls it
planned for deprecation. Run `kubectl debug --help` on your own kubectl version
to see the default it reports.

| Profile | Upstream description (paraphrased) | Result in a `restricted` namespace |
|---|---|---|
| `general` | A reasonable set of generic properties | Refused: the restricted controls are not all set |
| `baseline` | Compatible with the baseline standard | Refused: baseline is weaker than restricted |
| `restricted` | Compatible with the restricted standard | Admitted in the catalog Pod, which supplies the UID |
| `netadmin` | Includes network administrator privileges | Refused: adds capabilities beyond the restricted set |
| `sysadmin` | Includes system administrator (root) privileges | Refused: privileged, so it fails every restricted control |

The upstream pages do not list the exact fields each profile sets, so read the
container back after you add it, rather than trusting the table. Run every
profile against the catalog Pod:

```sh
for p in general baseline restricted netadmin sysadmin; do
  kubectl debug -n bookstore "$POD" --image="$DBG" --profile="$p" \
    -c "dbg-$p" --target=catalog -- sleep 600
done
# The admitted container needs a moment to run, so wait for it
kubectl wait pod/"$POD" -n bookstore --timeout=60s \
  --for=jsonpath='{.status.ephemeralContainerStatuses[?(@.name=="dbg-restricted")].state.running.startedAt}'
kubectl describe pod -n bookstore "$POD" | sed -n '/^Ephemeral Containers:/,/^Conditions:/p'
```

The lab ran the loop and the describe, filtered to the container names and
states. The four refused attempts are deliberate: the loop asks for them, to
show what the namespace admits. Each refusal returned an admission error from
the API server.
The message names the Pod Security control that failed:

<!-- gate: output -->
```text
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
Warning: Non-root user is configured for the entire target Pod, and some capabilities granted by debug profile may not work. Please consider using "--custom" with a custom profile that specifies "securityContext.runAsUser: 0".
Error from server (Forbidden): pods "catalog-75d4db6d88-5fl4x" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "dbg-general" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "dbg-general" must set securityContext.capabilities.drop=["ALL"]; container "dbg-general" must not include "SYS_PTRACE" in securityContext.capabilities.add)
# ...
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
Error from server (Forbidden): pods "catalog-75d4db6d88-5fl4x" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "dbg-baseline" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "dbg-baseline" must set securityContext.capabilities.drop=["ALL"])
# ...
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
# ...
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
Warning: Non-root user is configured for the entire target Pod, and some capabilities granted by debug profile may not work. Please consider using "--custom" with a custom profile that specifies "securityContext.runAsUser: 0".
Error from server (Forbidden): pods "catalog-75d4db6d88-5fl4x" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "dbg-netadmin" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "dbg-netadmin" must set securityContext.capabilities.drop=["ALL"]; container "dbg-netadmin" must not include "NET_ADMIN", "NET_RAW" in securityContext.capabilities.add)
# ...
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
Warning: Non-root user is configured for the entire target Pod, and some capabilities granted by debug profile may not work. Please consider using "--custom" with a custom profile that specifies "securityContext.runAsUser: 0".
Error from server (Forbidden): pods "catalog-75d4db6d88-5fl4x" is forbidden: violates PodSecurity "restricted:latest": privileged (container "dbg-sysadmin" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "dbg-sysadmin" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "dbg-sysadmin" must set securityContext.capabilities.drop=["ALL"])
# ...
  dbg-restricted:
    State:          Running
```

Only `dbg-restricted` was admitted, and it is running. The other four never
reached the Pod's spec, so they left nothing behind. The admission message is
the check: read it, and do not reach for a weaker namespace.

> **Admitted is not the same as running.** The API server checks the security
> fields. The kubelet then checks the image user at start-up. The catalog Pod
> avoids that problem because its pod-level UID is inherited. Where a Pod has no
> pod-level `runAsUser`, the debug container needs its own non-zero UID. The
> kubectl help describes `--custom` as "a partial container spec to customize
> built-in debug profiles", so you can merge a UID in:
>
> ```sh
> printf '%s\n' '{"securityContext":{"runAsUser":65532}}' > debug-uid.json
> kubectl debug -n bookstore "$POD" --image="$DBG" --profile=restricted \
>   --custom=debug-uid.json -c debug-uid --target=catalog -- sleep 600
> rm -f debug-uid.json
> ```
>
> Check that the merged container still carries the restricted fields, by
> reading `spec.ephemeralContainers` back with `kubectl get pod -o yaml`.
> A merge that drops them would be refused, so the read-back is the proof.
> Section 3 runs this merge and reads the result.

When you need to change the debug container's command, not just look at the
process, use a copy. `--copy-to` creates a new Pod **in the same namespace**, so
the copy is held to the same rules as the original:

```sh
kubectl debug -n bookstore "$POD" --copy-to=catalog-debug \
  --set-image=catalog="$DBG" -c catalog --profile=restricted -- sleep 600
kubectl delete pod -n bookstore catalog-debug
```

The copy inherits the
catalog Pod's pod-level securityContext, so its busybox container runs as 65532
for the same reason the ephemeral container does. Delete the copy when you
finish, since it is a second Pod that holds the same Secrets.

**Who may add an ephemeral container.** Adding one is a permission, and so is
`exec`. Check that the workload's own ServiceAccount has neither. The lab ran
both checks against the `catalog-sa` identity:

```sh
kubectl auth can-i create pods --subresource=ephemeralcontainers -n bookstore \
  --as=system:serviceaccount:bookstore:catalog-sa
kubectl auth can-i create pods --subresource=exec -n bookstore \
  --as=system:serviceaccount:bookstore:catalog-sa
```

<!-- gate: output -->
```text
no
# ...
no
```

Both answers are `no`, as they should be. On-call people get the two
subresources through a Role you write for them, and that Role is the control
the Threats table names.

### 3. A same-UID debug container can read the target's environment

The merge from section 2 gives the debug container an explicit UID, and the
catalog process runs as the same UID. Run the merge, then read the container
back:

```sh
printf '%s\n' '{"securityContext":{"runAsUser":65532}}' > debug-uid.json
kubectl debug -n bookstore "$POD" --image="$DBG" --profile=restricted \
  --custom=debug-uid.json -c debug-uid --target=catalog -- sleep 600
rm -f debug-uid.json
kubectl wait pod/"$POD" -n bookstore --timeout=60s \
  --for=jsonpath='{.status.ephemeralContainerStatuses[?(@.name=="debug-uid")].state.running.startedAt}'
kubectl exec -n bookstore "$POD" -c debug-uid -- sh -c 'id -u; wget -qO- http://localhost:8080/healthz; echo; tr "\0" " " < /proc/1/cmdline; echo; tr "\0" "\n" < /proc/1/environ | grep -c "^DB_DSN="'
```

The lab ran the same commands and printed:

<!-- gate: output -->
```text
Targeting container "catalog". If you don't see processes from this container it may be because the container runtime doesn't support this feature.
# ...
65532
{"status":"ok"}
/catalog
1
```

The first line is the UID, 65532, the same as the catalog process. The health
check answers, and the command line shows the catalog's binary. The last line
counts the `DB_DSN` entries in the catalog's environment. It prints a count and
never a value, and here the count is 1. The debug container read the target's
environment.

That is the control, and it is weaker than the Threats table first implied. A
process may read the environment of a process with the same UID, and the
debug container has the same UID, so the kernel allows the read. Dropping every
capability does not stop it, because owning the process is enough
([proc(5)](https://man7.org/linux/man-pages/man5/proc.5.html)). `DB_DSN` is built
from the `db-credentials` Secret in `10-catalog-deploy.yaml`, so it carries the
database password. A debug session on the catalog therefore reads a secret.
That is why the RBAC in section 2 matters, and why each session is an audit
event.

### 4. Induced failure A: ImagePullBackOff (and its revert)

```sh
# DELIBERATE FAILURE: point catalog at a tag that does not exist.
kubectl set image deploy/catalog catalog=bookstore/catalog:nonexistent -n bookstore

# The rollout stalls, so this gives up after 60 seconds with an error:
kubectl rollout status deploy/catalog -n bookstore --timeout=60s

# DIAGNOSE (method: observe, then describe and Events; no logs, the container never ran):
kubectl get pods -n bookstore -l app=catalog     # the new Pod: ImagePullBackOff
kubectl describe pod -n bookstore -l app=catalog | sed -n '/^Events:/,$p'

# REVERT (back to the canonical image, known-good):
kubectl set image deploy/catalog catalog=bookstore/catalog:dev -n bookstore
kubectl rollout status deploy/catalog -n bookstore
```

The lab ran the failure, the diagnosis and the revert, and printed:

<!-- gate: output -->
```text
deployment.apps/catalog image updated
# ...
Waiting for deployment "catalog" rollout to finish: 1 out of 3 new replicas have been updated...
error: timed out waiting for the condition
# ...
NAME                       READY   STATUS             RESTARTS   AGE
catalog-59fd579fb-rsj8p    0/1     ImagePullBackOff   0          60s
catalog-75d4db6d88-5fl4x   1/1     Running            0          76s
catalog-75d4db6d88-7dfb9   1/1     Running            0          76s
catalog-75d4db6d88-hw7w4   1/1     Running            0          76s
# ...
Events:
  Type     Reason     Age                From               Message
  ----     ------     ----               ----               -------
# ...
  Normal   BackOff    23s (x2 over 55s)  kubelet            spec.containers{catalog}: Back-off pulling image "bookstore/catalog:nonexistent"
  Warning  Failed     23s (x2 over 55s)  kubelet            spec.containers{catalog}: Error: ImagePullBackOff
  Normal   Pulling    10s (x3 over 58s)  kubelet            spec.containers{catalog}: Pulling image "bookstore/catalog:nonexistent"
  Warning  Failed     8s (x3 over 56s)   kubelet            spec.containers{catalog}: Failed to pull image "bookstore/catalog:nonexistent": failed to pull and unpack image "docker.io/bookstore/catalog:nonexistent": failed to resolve reference "docker.io/bookstore/catalog:nonexistent": pull access denied, repository does not exist or may require authorization: server message: insufficient_scope: authorization failed
  Warning  Failed     8s (x3 over 56s)   kubelet            spec.containers{catalog}: Error: ErrImagePull
# ...
deployment.apps/catalog image updated
# ...
deployment "catalog" successfully rolled out
```

The cause is an image reference the registry cannot serve. In real life it is a
typo, a missing tag or a missing `imagePullSecret`. The Events explain it, not
the logs, because the container never started.

Notice what did not happen. With `maxUnavailable: 0` in
`10-catalog-deploy.yaml`, the Deployment keeps the old Ready Pods serving and
creates the new Pod one at a time. The rollout stalls and the old Pods keep
the Service's Endpoints. The failure shows as a stuck rollout, not as an
outage. The three old Pods above stayed `Running`.

### 5. Induced failure B: CrashLoopBackOff from a malformed DSN (and its revert)

Catalog reads `DB_DSN` once, at start-up. In `app/catalog/main.go`,
`pgxpool.New` parses the DSN and the process exits with status 1 if parsing
fails. The DSN below sets an invalid `sslmode` and no password, so no secret is
printed:

```sh
# DELIBERATE FAILURE: a DSN that does not parse. No password in the command.
kubectl set env deploy/catalog -n bookstore \
  "DB_DSN=host=postgres.bookstore.svc.cluster.local port=5432 sslmode=bogus"

# The new Pod crashes, so this gives up after 60 seconds with an error:
kubectl rollout status deploy/catalog -n bookstore --timeout=60s

# DIAGNOSE (method: status, then PREVIOUS logs, because the process exits):
kubectl get pods -n bookstore -l app=catalog     # the new Pod: CrashLoopBackOff
CRASH=$(kubectl get pods -n bookstore -l app=catalog \
  -o jsonpath='{.items[?(@.status.containerStatuses[0].restartCount>0)].metadata.name}' | awk '{print $1}')
kubectl logs -n bookstore "$CRASH" --previous --tail=5

# REVERT: re-apply the canonical Deployment, which restores DB_DSN from the manifest.
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml
kubectl rollout status deploy/catalog -n bookstore
```

The lab ran the same steps and printed:

<!-- gate: output -->
```text
deployment.apps/catalog env updated
# ...
Waiting for deployment "catalog" rollout to finish: 1 out of 3 new replicas have been updated...
Waiting for deployment "catalog" rollout to finish: 1 out of 3 new replicas have been updated...
error: timed out waiting for the condition
# ...
NAME                       READY   STATUS             RESTARTS      AGE
catalog-75d4db6d88-5fl4x   1/1     Running            0             2m18s
catalog-75d4db6d88-7dfb9   1/1     Running            0             2m18s
catalog-75d4db6d88-hw7w4   1/1     Running            0             2m18s
catalog-7988d6fc7-9mm46    0/1     CrashLoopBackOff   3 (21s ago)   61s
# ...
deployment.apps/catalog configured
# ...
deployment "catalog" successfully rolled out
```

The `--previous` log holds one JSON line from the crashed container. Its message
is the parser's complaint: the DSN cannot be parsed because `sslmode` is invalid.
That line names the database host, so the lab's copy is left out of the block
above. Its last clause reads `failed to configure TLS (sslmode is invalid)`.
That is the cause, a configuration the app rejects at start-up. `--previous`
shows the crashed container, which is the one that holds the error.

The revert is an `apply`, not `kubectl set env DB_DSN-`. Removing the variable
with `set env` deletes it from the live Deployment and does not bring back the
one in the manifest. Re-applying the file is the one revert that restores the
canonical object.

Notice what this failure is *not*. A DSN whose host does not resolve does not
crash catalog: `pgxpool.New` connects lazily, so the process starts, and
`/readyz` reports the database as unavailable. A readiness failure looks
different from a crash, and the next section shows it.

### 6. Induced failure C: readiness fails, and the Endpoints tell the rest

```sh
# DELIBERATE FAILURE: point the readiness probe at a path the app does not serve.
kubectl patch deploy/catalog -n bookstore --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/wrong"}]'

# The new Pod never becomes Ready, so this gives up after 60 seconds with an error:
kubectl rollout status deploy/catalog -n bookstore --timeout=60s

# DIAGNOSE (method: Running but not Ready, then describe the probe, then Endpoints):
kubectl get pods -n bookstore -l app=catalog     # one new Pod 0/1 READY; old Pods 1/1
kubectl describe pod -n bookstore -l app=catalog | sed -n '/^Events:/,$p'
kubectl get endpoints catalog -n bookstore       # still lists the old, Ready Pods

# REVERT: restore the canonical readiness path, which the app serves.
kubectl patch deploy/catalog -n bookstore --type=json -p='[
  {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/readyz"}]'
kubectl rollout status deploy/catalog -n bookstore
```

The lab ran the same steps and printed:

<!-- gate: output -->
```text
deployment.apps/catalog patched
# ...
Waiting for deployment "catalog" rollout to finish: 1 out of 3 new replicas have been updated...
Waiting for deployment "catalog" rollout to finish: 1 out of 3 new replicas have been updated...
error: timed out waiting for the condition
# ...
NAME                       READY   STATUS    RESTARTS   AGE
catalog-5d686cd8b-jwfxp    0/1     Running   0          60s
catalog-75d4db6d88-5fl4x   1/1     Running   0          3m19s
catalog-75d4db6d88-7dfb9   1/1     Running   0          3m19s
catalog-75d4db6d88-hw7w4   1/1     Running   0          3m19s
# ...
Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice
NAME      ENDPOINTS                                            AGE
catalog   10.244.0.35:8080,10.244.0.36:8080,10.244.0.37:8080   4m
# ...
Events:
  Type     Reason     Age                From               Message
  ----     ------     ----               ----               -------
# ...
  Normal   Pulled     59s                kubelet            spec.containers{catalog}: Container image "bookstore/catalog:dev" already present on machine and can be accessed by the pod
  Normal   Created    59s                kubelet            spec.containers{catalog}: Container created
  Normal   Started    58s                kubelet            spec.containers{catalog}: Container started
  Warning  Unhealthy  5s (x11 over 55s)  kubelet            spec.containers{catalog}: Readiness probe failed: HTTP probe failed with statuscode: 404
# ...
deployment.apps/catalog patched
# ...
deployment "catalog" successfully rolled out
```

The old Pods are still Ready, so they stay in the Service's Endpoints. The
Deployment's `maxUnavailable: 0` keeps them serving while the new Pod sits at
0/1. That is the protection working: a bad probe on a rolling update stalls the
rollout and leaves traffic where it was. A Service with *no* Endpoints needs a
different cause: every Pod that matches the selector is not Ready, or the
selector matches no Pod at all (a label mismatch). Check both with
`kubectl get pods --show-labels` and the Service selector.

> **Bonus branch: NetworkPolicy block ([Part 02
> ch.06](../02-networking/06-network-policies.md)).** With
> `60-networkpolicy.yaml` applied, omitting the DNS-egress allow (or a
> one-sided app allow) presents as "name resolution failed" or "connection
> timed out" with healthy Pods and correct Endpoints. That pattern is the tell
> that the network layer is the cause. The lab did not induce this branch. The
> kind cluster in [Part 00 ch.07](../00-foundations/07-local-cluster-setup.md)
> enforces NetworkPolicy and shows a denied request there, so the branch can be
> reproduced on that cluster. NetworkPolicy needs the allow on **both** ends.
> Revert by re-applying the whole `60-networkpolicy.yaml`, which is the
> whitelist-correct file.

### 7. OOMKilled: diagnosed, not induced

This chapter does not induce OOMKilled. The bookstore LimitRange sets a 16Mi
floor on memory requests and limits (`00-namespace.yaml`), so a throwaway copy
cannot use the very small limit an OOM drill would need. Diagnose OOMKilled
from the same fields the tree names:

```sh
kubectl describe pod -n bookstore -l app=catalog | grep -A3 'Last State'
#   Last State: Terminated   Reason: OOMKilled   Exit Code: 137
```

Exit 137 is 128 + SIGKILL, the kernel's OOM killer reaping a container over its
memory limit. The fix is to raise the limit to the real working set, which
[Part 01 ch.03](../01-core-workloads/03-resources-and-qos.md) explains.

### 8. Verify the cluster is back to known-good (the discipline check)

```sh
kubectl rollout status deploy/catalog -n bookstore
kubectl get pods -n bookstore                    # all Running and Ready, as in step 0
kubectl get deploy catalog -n bookstore -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
#   bookstore/catalog:dev   ← reverted; NO canonical manifest was ever edited
git status --porcelain -- examples/bookstore/    # prints nothing when no file changed
```

**Check your work.** From the repository root, `make lab-check CH=08.03` tells
you which points of this lab are done and which are not yet. It covers steps 1
to 6. For each of the three failures it looks for the ReplicaSet the failure
left behind, and its last point, that the catalog is as the manifest has it,
also holds before you start. Run it before you delete the cluster:

```sh
kind delete cluster --name bookstore
```

The lab ran the first three commands after its reverts and printed:

<!-- gate: output -->
```text
NAME                       READY   STATUS        RESTARTS   AGE
catalog-5d686cd8b-jwfxp    0/1     Terminating   0          63s
catalog-75d4db6d88-5fl4x   1/1     Running       0          3m22s
catalog-75d4db6d88-7dfb9   1/1     Running       0          3m22s
catalog-75d4db6d88-hw7w4   1/1     Running       0          3m22s
db-migrate-h4c2p           0/1     Completed     0          3m35s
postgres-0                 1/1     Running       0          4m4s
redis-574bb544f-8dzlq      1/1     Running       0          4m4s
# ...
bookstore/catalog:dev
```

The git check prints nothing when no file under `examples/bookstore/` changed.
Any line it prints names a file that an imperative step should not have touched.
Ephemeral containers are removed only when their Pod goes, so a Pod you debugged
keeps them until its ReplicaSet replaces it or the cluster is deleted.

## Node-level debugging

> **Below the API.** This section and the NotReady runbook below work from
> the API and one debug Pod. When `kubectl` stops answering, or the cause is
> the kubelet, the runtime or the kernel on the node, [Part
> 19](../19-running-kubernetes-yourself/README.md) goes down a layer:
> [19.03](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md)
> reads a failed Pod start from the node, and
> [19.05](../19-running-kubernetes-yourself/05-control-plane-failure-drills.md)
> finds the broken control-plane component.

`kubectl debug node/<NODE>` is not a debug container in an existing Pod. It
creates a new Pod that runs in the node's host IPC, network and PID namespaces,
with the node's root filesystem mounted at `/host`. The upstream debug page
describes this node example. With the default profile that Pod is not
privileged, so some process and kernel views fail. `--profile=sysadmin` makes
it privileged.

Treat that as what it is. The Pod reads the host filesystem and the processes
of every container on the node, and the node's own credentials sit on that
filesystem. A user who can create that Pod has root-equivalent access to the
node and to every workload scheduled there, which is more than any single
workload's Secret. That is why the Pod runs only in a namespace you register,
and never in `bookstore` or `default`.

The namespace is a dedicated one, named `node-debug`, that holds nothing but
node debugger Pods. Its Pod Security labels are the privileged level for
enforce, and `restricted` for audit and warn, so anything beyond the node
debugger still shows up as a warning:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: node-debug
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

The exception is registered in `security/namespace-exceptions.yaml` as
`node-debug`, with its reason, the Pod Security standard it relies on, this
chapter and an expiry date. Apply the namespace, then run the node debugger in
it. Name the namespace on every node-debug command, because the Pod lands in the
current namespace otherwise, and the current namespace is `default` unless you
changed it.

First, the same Pod in `bookstore`, which must be refused. The lab used the node
of its own cluster, so the node name below is the lab's:

```sh
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl debug node/$NODE -n bookstore --profile=sysadmin --image="$DBG"
```

Then the registered namespace, where the same Pod is admitted:

```sh
kubectl apply -f node-debug-namespace.yaml     # the manifest above
kubectl debug node/$NODE -n node-debug --profile=sysadmin --image="$DBG"
kubectl get pods -n node-debug -o wide
kubectl get pod <NODE-DEBUGGER-POD> -n node-debug \
  -o jsonpath='hostPID={.spec.hostPID} hostNetwork={.spec.hostNetwork} hostIPC={.spec.hostIPC} node={.spec.nodeName}'
```

The lab ran these commands in order and printed:

<!-- gate: output -->
```text
Creating debugging pod node-debugger-sf-pilot-control-plane-qqwxf with container debugger on node sf-pilot-control-plane.
Error from server (Forbidden): pods "node-debugger-sf-pilot-control-plane-qqwxf" is forbidden: violates PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true, hostIPC=true), privileged (container "debugger" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "debugger" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "host-root" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "debugger" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "debugger" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
# ...
Creating debugging pod node-debugger-sf-pilot-control-plane-2ztjk with container debugger on node sf-pilot-control-plane.
Warning: would violate PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true, hostIPC=true), privileged (container "debugger" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "debugger" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "host-root" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "debugger" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "debugger" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
# ...
NAME                                         READY   STATUS              RESTARTS   AGE   IP           NODE                     NOMINATED NODE   READINESS GATES
node-debugger-sf-pilot-control-plane-2ztjk   0/1     ContainerCreating   0          1s    172.18.0.2   sf-pilot-control-plane   <none>           <none>
# ...
hostPID=true hostNetwork=true hostIPC=true node=sf-pilot-control-plane
```

The refusal names every host-level control that failed. The same Pod in
`node-debug` is created, and the warning it prints is the audit and warn labels
at work. Its spec shows the three host namespaces set to `true` on the node. A
namespace that is not registered gets the refusal above, and a namespace that
is registered gets the Pod.

Keep the rules that follow with the namespace:

- Grant `pods/create` in `node-debug` to on-call only, and treat each use as a
  breakglass event ([Part 15
  ch.09](../15-day-to-day-production-ops/09-hotfix-workflow-and-breakglass.md)).
- A sick node is usually cordoned, drained and replaced, not nursed. The
  cordon and drain discipline is in [ch.01](01-cluster-lifecycle.md). On a
  managed cluster the node belongs to the provider, so node debugging there is
  observation, with remediation done by replacing the node.
- Delete the node debugger Pods when you finish. They hold the node's host
  namespaces for as long as they run.

### Problems the kubelet does not report: node-problem-detector

The kubelet reports readiness and the three pressure conditions. A kernel that
logs a deadlock, a filesystem that remounts read-only or a container runtime
that hangs is not in that report, so the scheduler never hears of it. Node
Problem Detector (NPD) reads those logs. Its README splits what it finds in
two: a permanent problem that makes the node unavailable for Pods is reported
as a NodeCondition, and a temporary problem with limited impact is reported as
an Event. NPD only reports. It does not taint, cordon or repair a node, so
something else has to act on what it reports.

The recorded steps below ran in `labs/08-03-nodes.sh`, which builds a
three-node kind cluster of its own: one control-plane node and two workers,
with Pod Security `restricted` as the cluster default. To follow by hand, use a
cluster of that shape that you own. The commands use these names, and `$W1` is
the worker that received the test log lines:

```sh
CLUSTER=p08-03-nodes
NS=p08-03-nodes        # the test Deployments, restricted
NPDNS=p08-03-npd       # NPD and nothing else, privileged
W1=$CLUSTER-worker
```

The lab uses v1.37.0, the latest NPD release when the lab was written. The
DaemonSet pins the image by its index digest and keeps the tag in a comment.
The image carries its monitor configuration in `/config`, and its entrypoint
starts two log monitors, `kernel-monitor.json` and `readonly-monitor.json`, so
the lab needs no ConfigMap. The image sets no user, so it runs as root.

#### The namespace, and why it is not restricted

NPD reads the kernel log through the device file `/dev/kmsg`, which a Pod
reaches with a `hostPath` volume. The baseline level forbids `hostPath` and
privileged containers, and `restricted` forbids them too, so the namespace
that holds NPD has to be `privileged` for enforce. The rest of the cluster
does not follow it there. The namespace carries audit and warn at `restricted`
so that anything beyond what NPD needs still prints a warning, and it holds
this one DaemonSet and nothing else. It is the registered exception
`p08-03-npd` in `security/namespace-exceptions.yaml`, and a second namespace,
`p08-03-nodes`, stays `restricted` for the test workloads later in this
section. Save this as `namespaces.yaml` and apply it:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p08-03-nodes
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p08-03-npd
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
```

```sh
kubectl apply -f namespaces.yaml
kubectl get ns "$NS" "$NPDNS" -L pod-security.kubernetes.io/enforce -L pod-security.kubernetes.io/warn
```

<!-- gate: output -->
```text
namespace/p08-03-nodes created
namespace/p08-03-npd created
NAME           STATUS   AGE   ENFORCE      WARN
p08-03-nodes   Active   0s    restricted   restricted
p08-03-npd     Active   0s    privileged   restricted
```

#### The RBAC and the DaemonSet

NPD calls the API server to write node conditions and events. The permissions
are in the built-in ClusterRole `system:node-problem-detector`, which
Kubernetes does not bind to anything by default. The binding below gives it to
NPD's own ServiceAccount and to nothing else. The token is mounted, because
NPD needs it. Save this as `npd-rbac.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: node-problem-detector
  namespace: p08-03-npd
automountServiceAccountToken: true
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p08-03-npd
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:node-problem-detector
subjects:
  - kind: ServiceAccount
    name: node-problem-detector
    namespace: p08-03-npd
```

Here is what stays tight in the DaemonSet. The container keeps a read-only
root filesystem (with `/tmp` as an `emptyDir`), the digest-pinned image, a CPU
request and a memory limit, and the `RuntimeDefault` seccomp profile. Its node
name comes from the downward API, because NPD reads `NODE_NAME`. The only
`hostPath` is `/dev/kmsg`, mounted read-only with `type: CharDevice`. What is
relaxed is `privileged: true`, the root user the image runs as, and that one
device. The toleration lets a Pod land on the control-plane node as well, so
all three nodes are watched. Save this as `npd.yaml`:

```yaml
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: node-problem-detector
  namespace: p08-03-npd
  labels:
    app: node-problem-detector
spec:
  selector:
    matchLabels:
      app: node-problem-detector
  template:
    metadata:
      labels:
        app: node-problem-detector
    spec:
      serviceAccountName: node-problem-detector
      automountServiceAccountToken: true
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: node-problem-detector
          # registry.k8s.io node-problem-detector v1.37.0, pinned by digest
          image: registry.k8s.io/node-problem-detector/node-problem-detector@sha256:a222c1bc31efe64a5698e8ba4ac7acf7f09f065eb2fbfb5c436488439decd69a
          args: ["--logtostderr"]
          env:
            - name: NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
          securityContext:
            privileged: true
            readOnlyRootFilesystem: true
          resources:
            requests:
              cpu: 20m
              memory: 64Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: kmsg
              mountPath: /dev/kmsg
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: kmsg
          hostPath:
            path: /dev/kmsg
            type: CharDevice
```

A privileged container cannot carry the full baseline. The static gate flags
this block for running as root, for `privileged`, for
`allowPrivilegeEscalation` and for the container's capabilities, and each
finding is accepted in `.trivyignore.yaml` with this
section as the reason. The Pod Security Standards say that privileged Pods
disable most security mechanisms, so a `capabilities.drop` list here would
add a line to the manifest and no control.

#### Two deliberate checks: what the namespace has to allow

Both checks below are deliberate. The first applies the DaemonSet, changed to
the restricted namespace, as a server-side dry run, to see which fields
`restricted` refuses:

```sh
sed "s/namespace: $NPDNS/namespace: $NS/" npd.yaml | kubectl apply --dry-run=server -f - 2>&1 | head -n 5
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:latest": privileged (container "node-problem-detector" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "node-problem-detector" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "node-problem-detector" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "kmsg" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "node-problem-detector" must set securityContext.runAsNonRoot=true)
daemonset.apps/node-problem-detector created (server dry run)
```

The warning names `privileged`, the missing `allowPrivilegeEscalation: false`
and capability drop, the `hostPath` volume and the missing `runAsNonRoot`. The
second check asks how little privilege the log needs. A Pod can read the
kernel log only if the node lets it, so the lab looked at the node first. On
the runner `kernel.dmesg_restrict` was `1`, and `/dev/kmsg` was owned by root.
Then three probe Pods ran the same image, on the same worker, with the same
`/dev/kmsg` mount and only the read-only monitor. They differ only in the
container's `securityContext`. The probe manifests are in the lab script, and
each Pod's context is printed back below. The three contexts are:

```yaml
# probe-a: root, not privileged, the SYSLOG capability added
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    add: ["SYSLOG"]
    drop: ["ALL"]
  privileged: false
  runAsUser: 0
```

```yaml
# probe-b: privileged, but not root
securityContext:
  privileged: true
  runAsGroup: 65534
  runAsNonRoot: true
  runAsUser: 65534
```

```yaml
# probe-c: privileged, and root, because the image runs as root
securityContext:
  privileged: true
```

```sh
docker exec "$W1" cat /proc/sys/kernel/dmesg_restrict
docker exec "$W1" stat -c '%n %A %U:%G' /dev/kmsg
kubectl apply -f npd-rbac.yaml
for p in a b c; do kubectl apply -f probe-$p.yaml 2>&1 | grep -v '^Warning'; done
for p in a b c; do
  echo "probe-$p: $(kubectl get pod probe-$p -n "$NPDNS" -o jsonpath='{.spec.containers[0].securityContext}')"
  echo "  phase: $(kubectl get pod probe-$p -n "$NPDNS" -o jsonpath='{.status.phase}')"
  echo "  log: $(kubectl logs probe-$p -n "$NPDNS" | grep -m1 -oE 'failed to create kmsg parser: .*|Problem detector started')"
done
```

<!-- gate: output -->
```text
dmesg_restrict on the node: 1
/dev/kmsg crw-r--r-- root:root
# ...
serviceaccount/node-problem-detector created
clusterrolebinding.rbac.authorization.k8s.io/p08-03-npd created
pod/probe-a created
pod/probe-b created
pod/probe-c created
# ...
probe-a: {"allowPrivilegeEscalation":false,"capabilities":{"add":["SYSLOG"],"drop":["ALL"]},"privileged":false,"runAsUser":0}
  phase: Failed
  log: failed to create kmsg parser: open /dev/kmsg: operation not permitted
probe-b: {"privileged":true,"runAsGroup":65534,"runAsNonRoot":true,"runAsUser":65534}
  phase: Failed
  log: failed to create kmsg parser: open /dev/kmsg: operation not permitted
probe-c: {"privileged":true}
  phase: Running
  log: Problem detector started
```

Only the root and privileged probe opened the device. Neither a privileged
container that runs as a non-root user nor a root container with `SYSLOG`
did. On the runner, that is why the namespace is `privileged` and not
something narrower, and why the DaemonSet runs as root. The probes show only
which security contexts opened the device on this runner. They do not isolate
the cause, and the lab did not test it.
The script deletes the three probe Pods before the install.

#### Install it and read what it starts

The install prints the namespace's `warn` label at work: the same
`would violate PodSecurity "restricted:latest"` warning as the dry run, because
the DaemonSet is still not restricted-shaped. The output below leaves that line
out. The rollout puts one Pod on each node, the control plane included:

```sh
kubectl apply -f npd.yaml
kubectl rollout status daemonset/node-problem-detector -n "$NPDNS" --timeout=180s
kubectl get pods -n "$NPDNS" -o wide
```

<!-- gate: output -->
```text
daemonset.apps/node-problem-detector created
Waiting for daemon set "node-problem-detector" rollout to finish: 0 of 3 updated pods are available...
Waiting for daemon set "node-problem-detector" rollout to finish: 1 of 3 updated pods are available...
Waiting for daemon set "node-problem-detector" rollout to finish: 2 of 3 updated pods are available...
daemon set "node-problem-detector" successfully rolled out
NAME                          READY   STATUS    RESTARTS   AGE   IP           NODE                         NOMINATED NODE   READINESS GATES
node-problem-detector-4p95m   1/1     Running   0          4s    10.244.1.2   p08-03-nodes-worker2         <none>           <none>
node-problem-detector-lqc8q   1/1     Running   0          4s    10.244.2.5   p08-03-nodes-worker          <none>           <none>
node-problem-detector-wjxmc   1/1     Running   0          4s    10.244.0.5   p08-03-nodes-control-plane   <none>           <none>
```

Each Pod started the two log monitors, and each node now carries NPD's
conditions, all `False`. The last command prints the `rules` of the read-only
monitor, which is the whole definition of what raises `ReadonlyFilesystem`:

```sh
kubectl logs daemonset/node-problem-detector -n "$NPDNS" 2>/dev/null | grep -E 'Start log monitor|Problem detector started' | sed -E 's/^[IEWF][0-9]+ [0-9:.]+ +[0-9]+ //'
kubectl get nodes -o custom-columns='NODE:.metadata.name,READONLY:.status.conditions[?(@.type=="ReadonlyFilesystem")].status,DEADLOCK:.status.conditions[?(@.type=="KernelDeadlock")].status'
kubectl exec daemonset/node-problem-detector -n "$NPDNS" -- sed -n '/"rules"/,$p' /config/readonly-monitor.json 2>/dev/null
```

<!-- gate: output -->
```text
log_monitor.go:113] Start log monitor /config/kernel-monitor.json
log_monitor.go:113] Start log monitor /config/readonly-monitor.json
problem_detector.go:77] Problem detector started
# ...
NODE                         READONLY   DEADLOCK
p08-03-nodes-control-plane   False      False
p08-03-nodes-worker          False      False
p08-03-nodes-worker2         False      False
# ...
  "rules": [
    {
      "type": "permanent",
      "condition": "ReadonlyFilesystem",
      "reason": "FilesystemIsReadOnly",
      "pattern": "Remounting filesystem read-only"
    }
  ]
}
```

### Reading what NPD raises

NPD sees only what the kernel writes to its log. The lab wrote test lines to
`/dev/kmsg` on one worker with `docker exec`, which is the kind equivalent of
logging in to the node. NPD's README documents this test. The line needs the
`kernel: ` prefix, with a space after the colon.

A temporary problem becomes an Event. This line matches the `KernelOops` rule
in `kernel-monitor.json`:

```sh
docker exec "$W1" sh -c "echo 'kernel: BUG: unable to handle kernel NULL pointer dereference at TESTING' > /dev/kmsg"
kubectl get events -A --field-selector reason=KernelOops
```

<!-- gate: output -->
```text
NAMESPACE   LAST SEEN   TYPE      REASON       OBJECT                            MESSAGE
default     0s          Warning   KernelOops   node/p08-03-nodes-control-plane   kernel: BUG: unable to handle kernel NULL pointer dereference at TESTING
default     0s          Warning   KernelOops   node/p08-03-nodes-worker          kernel: BUG: unable to handle kernel NULL pointer dereference at TESTING
default     0s          Warning   KernelOops   node/p08-03-nodes-worker2         kernel: BUG: unable to handle kernel NULL pointer dereference at TESTING
```

The line went to one worker, and all three nodes raised the event. That is a
property of kind, not of NPD. Each kind node is a container on the host's
kernel, so they all read the same kernel log. The lab observed this and did
not check it against an upstream statement. On a real cluster each node has its
own kernel log.

A permanent problem becomes a node condition. This line matches the rule in
`readonly-monitor.json`, so `ReadonlyFilesystem` goes to `True`. The commands
read the worker's condition list, then the same condition on every node, then
the events, and last check whether the line changed anything real:

```sh
docker exec "$W1" sh -c "echo 'kernel: EXT4-fs (sda1): Remounting filesystem read-only' > /dev/kmsg"
kubectl get node "$W1" -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}{"\n"}{end}'
kubectl get nodes -o custom-columns='NODE:.metadata.name,READONLY:.status.conditions[?(@.type=="ReadonlyFilesystem")].status'
kubectl get events -A --field-selector reason=FilesystemIsReadOnly
docker exec "$W1" sh -c 'touch /tmp/rw-probe && echo "the filesystem is still writable" && rm /tmp/rw-probe'
kubectl get node "$W1" -o jsonpath='unschedulable={.spec.unschedulable} taints={.spec.taints}{"\n"}'
```

<!-- gate: output -->
```text
XfsShutdown=False reason=XfsHasNotShutDown
CperHardwareErrorFatal=False reason=CperHardwareHasNoFatalError
ReadonlyFilesystem=True reason=FilesystemIsReadOnly
KernelDeadlock=False reason=KernelHasNoDeadlock
MemoryPressure=False reason=KubeletHasSufficientMemory
DiskPressure=False reason=KubeletHasNoDiskPressure
PIDPressure=False reason=KubeletHasSufficientPID
Ready=True reason=KubeletReady
# ...
NODE                         READONLY
p08-03-nodes-control-plane   True
p08-03-nodes-worker          True
p08-03-nodes-worker2         True
# ...
NAMESPACE   LAST SEEN   TYPE      REASON                 OBJECT                            MESSAGE
default     3s          Warning   FilesystemIsReadOnly   node/p08-03-nodes-control-plane   Node condition ReadonlyFilesystem is now: True, reason: FilesystemIsReadOnly, message: "kernel: EXT4-fs (sda1): Remounting filesystem read-only"
default     3s          Warning   FilesystemIsReadOnly   node/p08-03-nodes-worker          Node condition ReadonlyFilesystem is now: True, reason: FilesystemIsReadOnly, message: "kernel: EXT4-fs (sda1): Remounting filesystem read-only"
default     3s          Warning   FilesystemIsReadOnly   node/p08-03-nodes-worker2         Node condition ReadonlyFilesystem is now: True, reason: FilesystemIsReadOnly, message: "kernel: EXT4-fs (sda1): Remounting filesystem read-only"
# ...
the filesystem is still writable
unschedulable= taints=
```

The condition is set, and nothing else changed. The filesystem was still
writable, and the node had no taint and was not unschedulable. The log line
was only text, and NPD trusted it. Nothing in the cluster acts on a condition
until a remedy system does. NPD's README names three, the Descheduler, the Node
Health Check operator and Cluster API's MachineHealthCheck. That is the
automated form of the earlier rule that a sick node is cordoned, drained and
replaced: the condition is the signal such a system watches.

Two limits follow from how NPD works. The rules come from the two JSON files
in the image, so a log line that no rule matches raises nothing. And the lab
did not watch whether a condition clears after the log goes quiet, so this
chapter claims no way to clear one. The lab did not restart NPD. It deleted
the cluster instead.

### A NotReady node: the runbook

The kubelet is the process that keeps a node's heartbeat going. When it stops,
the control plane sees the node go quiet, and what follows is the runbook for
a NotReady node. The lab stopped a kubelet, read what the API showed at each
step, and started it again. This is the manual version of what a managed
platform automates, which the next subsection covers. Run it only against a
cluster you own, because it stops a kubelet.

#### Setup: two Deployments, one with a short toleration

Both Deployments run in `p08-03-nodes`, carry the full baseline, and spread
one Pod per worker with a `topologySpreadConstraints` that honours the node
taints. The `probe-app` Pods tolerate the two NoExecute taints for 20
seconds, which keeps the lab fast. The `plain-app` Pods have no toleration of
their own, so they get the 300 seconds that Kubernetes adds by default. The
default and its reasons are in [Part 04
ch.02](../04-scheduling/02-affinity-taints-topology.md) and are not repeated
here. Both share one ServiceAccount, with its token off, because neither calls
the API. Save this as `apps.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe-app
  namespace: p08-03-nodes
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: probe-app
  namespace: p08-03-nodes
spec:
  replicas: 2
  selector:
    matchLabels:
      app: probe-app
  template:
    metadata:
      labels:
        app: probe-app
    spec:
      serviceAccountName: probe-app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      tolerations:
        - key: node.kubernetes.io/unreachable
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
        - key: node.kubernetes.io/not-ready
          operator: Exists
          effect: NoExecute
          tolerationSeconds: 20
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              app: probe-app
      containers:
        - name: app
          # busybox:1.36, pinned by digest
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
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
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: plain-app
  namespace: p08-03-nodes
spec:
  replicas: 2
  selector:
    matchLabels:
      app: plain-app
  template:
    metadata:
      labels:
        app: plain-app
    spec:
      serviceAccountName: probe-app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: DoNotSchedule
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              app: plain-app
      containers:
        - name: app
          # busybox:1.36, pinned by digest
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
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
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

Apply it, read both Pods' tolerations, and pick the target node, the one that
holds a `probe-app` Pod. Its Lease is the node's second heartbeat, next to the
status the kubelet posts, and its `renewTime` is the baseline for what follows.
The commands print the lab's names, and `$T` is the target node:

```sh
kubectl apply -f apps.yaml
kubectl rollout status deployment/probe-app deployment/plain-app -n "$NS" --timeout=180s
kubectl get pods -n "$NS" -o wide
kubectl get pod -n "$NS" -l app=plain-app -o jsonpath='{range .items[0].spec.tolerations[*]}{.key} {.effect} tolerationSeconds={.tolerationSeconds}{"\n"}{end}'
kubectl get pod -n "$NS" -l app=probe-app -o jsonpath='{range .items[0].spec.tolerations[*]}{.key} {.effect} tolerationSeconds={.tolerationSeconds}{"\n"}{end}'
T=$(kubectl get pods -n "$NS" -l app=probe-app -o jsonpath='{.items[0].spec.nodeName}')
echo "target node: $T"
kubectl get lease "$T" -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
echo "now                $(date -u +%Y-%m-%dT%H:%M:%SZ)"
```

<!-- gate: output -->
```text
serviceaccount/probe-app created
deployment.apps/probe-app created
deployment.apps/plain-app created
Waiting for deployment "probe-app" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "probe-app" rollout to finish: 1 of 2 updated replicas are available...
deployment "probe-app" successfully rolled out
Waiting for deployment "plain-app" rollout to finish: 0 of 2 updated replicas are available...
Waiting for deployment "plain-app" rollout to finish: 1 of 2 updated replicas are available...
deployment "plain-app" successfully rolled out
# ...
NAME                         READY   STATUS    RESTARTS   AGE   IP           NODE                   NOMINATED NODE   READINESS GATES
plain-app-6d85458977-pprdb   1/1     Running   0          3s    10.244.2.7   p08-03-nodes-worker    <none>           <none>
plain-app-6d85458977-vs844   1/1     Running   0          3s    10.244.1.4   p08-03-nodes-worker2   <none>           <none>
probe-app-84f784cbdf-g86tq   1/1     Running   0          3s    10.244.2.6   p08-03-nodes-worker    <none>           <none>
probe-app-84f784cbdf-rljdp   1/1     Running   0          3s    10.244.1.3   p08-03-nodes-worker2   <none>           <none>
# ...
node.kubernetes.io/not-ready NoExecute tolerationSeconds=300
node.kubernetes.io/unreachable NoExecute tolerationSeconds=300
node.kubernetes.io/unreachable NoExecute tolerationSeconds=20
node.kubernetes.io/not-ready NoExecute tolerationSeconds=20
# ...
target node: p08-03-nodes-worker
lease renewed at 2026-12-11T06:40:21.810002Z
now                2026-12-11T06:40:30Z
```

The first two toleration lines belong to `plain-app`, the default pair of 300
seconds. The last two belong to `probe-app`, 20 seconds. Each worker holds one
Pod of each Deployment.

#### The deliberate step: stop the kubelet

This is a deliberate failure. It stops the kubelet on a kind node you own, so
the control plane stops hearing from the node. The containers on the node keep
running, because the container runtime is a separate process. The lab ran
this only against the cluster its script built. On a real node you would do
this over SSH. On a kind node the equivalent is `docker exec`:

```sh
docker exec "$T" systemctl stop kubelet
docker exec "$T" systemctl is-active kubelet
```

The lab then sampled the node every 3 seconds with a small loop in the script
and printed a line only when the Ready status or the taints changed. The
`t+` figure is the seconds since the stop. `kubectl get node "$T" -w` shows
the same status change as it happens:

<!-- gate: output -->
```text
inactive
# kubectl get node "$T" -w, sampled here every 3 s; a line is printed when the Ready status or the taints change
t+001s Ready=True taints=[]
t+047s Ready=Unknown taints=[node.kubernetes.io/unreachable:NoSchedule,node.kubernetes.io/unreachable:NoExecute]
```

#### Runbook step 1: read what the control plane sees

Start with the API and not the node. Ready is `Unknown` with the reason
`NodeStatusUnknown`, which means the node controller has stopped hearing from
the kubelet. A node has two heartbeats, its status and its Lease in
`kube-node-lease`, and a Lease whose `renewTime` stopped moving confirms it.
Then read the taints. The node controller adds `node.kubernetes.io/unreachable`
for `Unknown`, with both effects, `NoSchedule` and `NoExecute`. It adds the
taint when Ready has been `Unknown` longer than
`--node-monitor-grace-period`, which defaults to 50 seconds. A node that
reports `Ready=False` gets `node.kubernetes.io/not-ready` instead.

```sh
kubectl get node "$T" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}{"\n"}'
kubectl get node "$T" -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{" added "}{.timeAdded}{"\n"}{end}'
kubectl get lease "$T" -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
kubectl get nodes
```

<!-- gate: output -->
```text
Unknown NodeStatusUnknown: Kubelet stopped posting node status.
node.kubernetes.io/unreachable:NoSchedule added 2026-12-11T06:41:15Z
node.kubernetes.io/unreachable:NoExecute added 2026-12-11T06:41:15Z
lease renewed at 2026-12-11T06:40:21.810002Z
NAME                         STATUS     ROLES           AGE    VERSION
p08-03-nodes-control-plane   Ready      control-plane   102s   v1.37.0
p08-03-nodes-worker          NotReady   <none>          87s    v1.37.0
p08-03-nodes-worker2         Ready      <none>          87s    v1.37.0
```

The Lease was last renewed at 06:40:21Z, and the taints went on at 06:41:15Z,
about 53 seconds later. That is close to the 50 second default grace period.

#### Runbook step 2: read what happens to the Pods

A Pod with the default toleration stays bound to the node for 300 seconds. A
Pod with `tolerationSeconds: 20` is evicted once the taint has been on the node
for that long. The lab sampled the Pods every 3 seconds. The last column is the
Pod's `deletionTimestamp`, and `<none>` means it has none:

<!-- gate: output -->
```text
# kubectl get pods -n "$NS" -o wide, sampled every 3 s until the Pod of probe-app on the target node is gone from its Deployment
t+048s
plain-app-6d85458977-pprdb   p08-03-nodes-worker    Running   <none>
plain-app-6d85458977-vs844   p08-03-nodes-worker2   Running   <none>
probe-app-84f784cbdf-g86tq   p08-03-nodes-worker    Running   <none>
probe-app-84f784cbdf-rljdp   p08-03-nodes-worker2   Running   <none>
t+067s
plain-app-6d85458977-pprdb   p08-03-nodes-worker    Running   <none>
plain-app-6d85458977-vs844   p08-03-nodes-worker2   Running   <none>
probe-app-84f784cbdf-g86tq   p08-03-nodes-worker    Running   2026-12-11T06:41:40Z
probe-app-84f784cbdf-gjbcl   p08-03-nodes-worker2   Running   <none>
probe-app-84f784cbdf-rljdp   p08-03-nodes-worker2   Running   <none>
```

The `probe-app` Pod on the stopped node has a `deletionTimestamp` of
06:41:40Z, 25 seconds after the taint. The API defines that field as the time
the object is expected to be gone, which is after the grace period. This Pod's
grace period is 5 seconds, so the eviction itself came about 20 seconds after
the taint, the length of the toleration. The sampling did not catch the
instant. A replacement Pod, `probe-app-84f784cbdf-gjbcl`, appeared on the
other worker. The `plain-app` Pods were untouched. Then the lab read the Pods,
the eviction event and the node's own event:

```sh
kubectl get pods -n "$NS" -o wide
kubectl get events -n "$NS" --field-selector reason=TaintManagerEviction
kubectl get events -A --field-selector involvedObject.name="$T",reason=NodeNotReady
```

<!-- gate: output -->
```text
NAME                         READY   STATUS        RESTARTS   AGE   IP           NODE                   NOMINATED NODE   READINESS GATES
plain-app-6d85458977-pprdb   1/1     Running       0          70s   10.244.2.7   p08-03-nodes-worker    <none>           <none>
plain-app-6d85458977-vs844   1/1     Running       0          70s   10.244.1.4   p08-03-nodes-worker2   <none>           <none>
probe-app-84f784cbdf-g86tq   1/1     Terminating   0          70s   10.244.2.6   p08-03-nodes-worker    <none>           <none>
probe-app-84f784cbdf-gjbcl   1/1     Running       0          2s    10.244.1.5   p08-03-nodes-worker2   <none>           <none>
probe-app-84f784cbdf-rljdp   1/1     Running       0          70s   10.244.1.3   p08-03-nodes-worker2   <none>           <none>
# ...
LAST SEEN   TYPE     REASON                 OBJECT                           MESSAGE
2s          Normal   TaintManagerEviction   pod/probe-app-84f784cbdf-g86tq   Marking for deletion Pod p08-03-nodes/probe-app-84f784cbdf-g86tq
NAMESPACE   LAST SEEN   TYPE     REASON         OBJECT                     MESSAGE
default     22s         Normal   NodeNotReady   node/p08-03-nodes-worker   Node p08-03-nodes-worker status is now: NodeNotReady
```

The evicted Pod stays `Terminating`. The kubelet is the process that would
confirm the Pod is gone, and it is stopped, so the Pod object waits. The
container is still running on the node:

```sh
docker exec "$T" crictl ps --name app
```

<!-- gate: output -->
```text
CONTAINER           IMAGE               CREATED              STATE               NAME                ATTEMPT             POD ID              POD                          NAMESPACE
ea5ba0a00934f       b116e15507444       About a minute ago   Running             app                 0                   6de9468675643       plain-app-6d85458977-pprdb   p08-03-nodes
23591d789975f       b116e15507444       About a minute ago   Running             app                 0                   e7e8a08626e8b       probe-app-84f784cbdf-g86tq   p08-03-nodes
```

Both containers run, the evicted `probe-app` one included. The Kubernetes
documentation says the same: Pods scheduled for deletion may continue to run
on a partitioned node. The API reference for `deletionTimestamp` adds that
under a network partition the object may exist after that time until an
administrator or automated process can determine that it is fully terminated.
This is the data-safety point. For a StatefulSet, or a Pod with a
ReadWriteOnce volume, eviction alone is not failover. The old container may
still hold the data, so do not start a second writer until you know the node
has stopped.

#### Runbook step 3: why this lab's nodes evict at all

Eviction is rate limited by zone. With one of three nodes down, the unhealthy
fraction of the zone is 0.33. That is below `--unhealthy-zone-threshold`,
which defaults to 0.55, so eviction goes on. A zone at or above the threshold,
in a cluster of 50 nodes or fewer, stops evicting. With two of three nodes
down in this lab, the same rule says the Pods would have stayed put. The lab
did not test that case. DaemonSet Pods, NPD's among them, tolerate both taints
with no `tolerationSeconds`, so these taints never evict them.

#### Runbook step 4: start the kubelet again

This is the recovery half of the lab:

```sh
docker exec "$T" systemctl start kubelet
docker exec "$T" systemctl is-active kubelet
```

<!-- gate: output -->
```text
active
t+000s Ready=Unknown taints=[node.kubernetes.io/unreachable:NoExecute]
t+004s Ready=True taints=[]
```

The node was Ready, with no taints, 4 seconds after the start. The
`NoSchedule` taint was already gone at the first sample. The old Pod is
removed once the kubelet is back and can confirm it, which `kubectl wait`
shows. `$OLD` is the name of the evicted Pod, `probe-app-84f784cbdf-g86tq` in
the lab:

```sh
kubectl wait --for=delete pod/"$OLD" -n "$NS" --timeout=90s
kubectl get nodes
kubectl get pods -n "$NS" -o wide
```

<!-- gate: output -->
```text
pod/probe-app-84f784cbdf-g86tq condition met
# ...
NAME                         STATUS   ROLES           AGE    VERSION
p08-03-nodes-control-plane   Ready    control-plane   2m8s   v1.37.0
p08-03-nodes-worker          Ready    <none>          113s   v1.37.0
p08-03-nodes-worker2         Ready    <none>          113s   v1.37.0
NAME                         READY   STATUS    RESTARTS   AGE   IP           NODE                   NOMINATED NODE   READINESS GATES
plain-app-6d85458977-pprdb   1/1     Running   0          77s   10.244.2.7   p08-03-nodes-worker    <none>           <none>
plain-app-6d85458977-vs844   1/1     Running   0          77s   10.244.1.4   p08-03-nodes-worker2   <none>           <none>
probe-app-84f784cbdf-gjbcl   1/1     Running   0          9s    10.244.1.5   p08-03-nodes-worker2   <none>           <none>
probe-app-84f784cbdf-rljdp   1/1     Running   0          77s   10.244.1.3   p08-03-nodes-worker2   <none>           <none>
```

The `plain-app` Pods were never touched. Nothing moved back, and the
replacement Pod stays where it is. The spread constraint applies when a Pod is
scheduled, so both `probe-app` Pods now run on `p08-03-nodes-worker2`, and none
runs on `p08-03-nodes-worker`. A new rollout, or deleting a Pod, rebalances
them.

#### Runbook step 5: when it is not a stopped kubelet

A stopped kubelet is the easy case. A real failure may be a kubelet that runs
but cannot reach the API server, a container runtime that hangs, a full disk
or a network fault. Read the kubelet's journal on the node, check the runtime
with `crictl ps`, and check the disk and the network. If the kubelet will not
start, the journal usually says why. The lab's first runs found
`inotify_init: too many open files` there, which the note at the start of the
hands-on describes.

Last, the lab deleted what it had created, and the cluster with it:

```sh
kubectl delete -f apps.yaml --wait=true
kubectl delete -f npd.yaml --wait=true
kubectl delete -f npd-rbac.yaml
kubectl delete -f namespaces.yaml --wait=true
kind delete cluster --name "$CLUSTER"
```

<!-- gate: output -->
```text
serviceaccount "probe-app" deleted from p08-03-nodes namespace
deployment.apps "probe-app" deleted from p08-03-nodes namespace
deployment.apps "plain-app" deleted from p08-03-nodes namespace
daemonset.apps "node-problem-detector" deleted from p08-03-npd namespace
serviceaccount "node-problem-detector" deleted from p08-03-npd namespace
clusterrolebinding.rbac.authorization.k8s.io "p08-03-npd" deleted
namespace "p08-03-nodes" deleted
namespace "p08-03-npd" deleted
# ...
Deleting cluster "p08-03-nodes" ...
Deleted nodes: ["p08-03-nodes-worker" "p08-03-nodes-worker2" "p08-03-nodes-control-plane"]
```

### Auto-repair on managed platforms

On a self-managed cluster you replace a node that is not healthy, as the
earlier rule says. A managed platform can do that for you. It watches the
node's health and repairs it, usually by draining and re-creating the node.
The runbook above is the manual form of that repair. Nothing in this
subsection was run, and the lab used no cloud account. The text below comes
from the providers' documentation, which is linked in Further reading.

On GKE, node auto-repair runs on each node pool. A node is repaired when it
reports NotReady on consecutive checks for about 10 minutes, when it reports
no status for about 10 minutes, or when its boot disk has been out of space
for about 30 minutes. The repair drains the node and re-creates it under the
same name. GKE waits one hour for the drain to finish, then shuts the node
down. Autopilot always repairs, and Standard node pools have it on by
default. Each repair shows up in `gcloud container operations list`, with an
`operationReason` such as `AUTO_REPAIR_LONG_UNHEALTHY`. The repair uses signals
from Node Problem Detector, which GKE enables by default on its COS and Ubuntu
nodes.

On EKS, the node monitoring agent reads node logs and sets a NodeCondition for
each category: `KernelReady`, `NetworkingReady`, `StorageReady`,
`ContainerRuntimeReady` and `AcceleratedHardwareReady`. Automatic node repair
acts on `Ready` and, with the agent installed, on those conditions. It acts
after 30 minutes for most of them and after 10 minutes for accelerated
hardware, and it replaces the node, or reboots it for some
accelerated-hardware reasons. It does not react to `DiskPressure`,
`MemoryPressure` or `PIDPressure`. It stops taking new actions when more than
20 percent of the nodes in a group are unhealthy. For managed node groups
that limit applies only to groups of more than five nodes. Repair is on in
EKS Auto Mode and cannot be configured there. On a managed node group you
enable it with `--node-repair-config enabled=true`, or with
`nodeRepairConfig.enabled: true` in eksctl, and Karpenter supports it as
well.

The EKS repair page has one caveat for workloads. On Auto Mode, and on older
Karpenter releases, repair deletes Pods with a minimal grace period and
bypasses PodDisruptionBudgets. A workload that cannot take that has to
checkpoint its own state.

Compare this with the lab. An NPD condition is a signal, and it becomes a
repair only where the platform wires a remedy to it. On kind nothing does,
which is why the read-only example above ended with an untainted node that
still took Pods. On GKE and EKS the platform supplies the remedy, and the
policy that matters is how long it waits and what it does to the Pods.

### Cited, not run

The lab did not run the items below. Each one names the source the chapter
relies on instead.

- **Auto-repair on GKE and on EKS.** The lab used no cloud account. See the
  [GKE node auto-repair page][gke-repair], the [EKS node health
  page][eks-health] and the [EKS node repair page][eks-repair].
- **Clearing an NPD condition.** The lab never cleared `ReadonlyFilesystem`
  and deleted the cluster instead, so the chapter claims no way to clear one.
  See the [NPD README][npd-readme].
- **A remedy system acting on an NPD condition.** The Descheduler, the Node
  Health Check operator and Cluster API's MachineHealthCheck are named from
  the README's "Remedy systems" section. None was installed.
- **Why only the root, privileged probe opened `/dev/kmsg`, and whether a
  narrower context works elsewhere.** The probe results hold for the runner
  only. The lab did not change `kernel.dmesg_restrict`, and it did not test
  whether the runtime's device rules decide the result.
- **NPD's other monitors**, such as the container runtime monitor and the
  health checker. The lab ran only the two monitors the image starts by
  default.

[gke-repair]: https://docs.cloud.google.com/kubernetes-engine/docs/how-to/node-auto-repair
[eks-health]: https://docs.aws.amazon.com/eks/latest/userguide/node-health.html
[eks-repair]: https://docs.aws.amazon.com/eks/latest/userguide/node-repair.html
[npd-readme]: https://github.com/kubernetes/node-problem-detector/blob/v1.37.0/README.md

## How it works under the hood

- **Why `describe`/Events before logs.** Pod lifecycle failures (Pending,
  ImagePull, CreateContainerConfigError) happen **before the container's
  process ever runs**, so there is no log. The explanation is in the
  kubelet/scheduler **Events** on the Pod object, which `describe` surfaces.
  Logs only exist once the container started. For CrashLoop you want
  `--previous`, because the *current* container is in backoff (often with no
  fresh log) while the *crashed* one's stderr holds the cause.
- **What each status actually means.** `Pending` = the **scheduler** found no
  node (resources, affinity, taint or an unbound PVC), *or* **admission**
  rejected the Pod (PSA, quota, a webhook). It never bound to a node.
  `ImagePullBackOff` = the **kubelet** cannot pull the image (bad reference,
  auth, or not present) and is backing off. `CrashLoopBackOff` = the container
  **starts, then exits**, repeatedly, with exponential backoff. `OOMKilled`
  (exit 137 = 128 + SIGKILL) = the cgroup memory **limit** was exceeded and
  the kernel OOM killer reaped the container ([Part 01
  ch.03](../01-core-workloads/03-resources-and-qos.md)). `Evicted` = the
  **kubelet** reclaimed the Pod under **node pressure** (memory or disk).
  `CreateContainerConfigError` = a referenced **ConfigMap or Secret key is
  missing**, so the container spec cannot be materialised.
- **No Endpoints is a labels or readiness fact.** A Service's EndpointSlice is
  the set of Pods that **match its selector** *and* are **Ready**. So a Service
  with no backends is one of: (a) a `Service.spec.selector` that matches no
  Pod's labels ([Part 02 ch.02](../02-networking/02-services.md)), or (b) every
  matching Pod is **not Ready**, so the readiness probe pulled them out
  ([Part 01 ch.02](../01-core-workloads/02-health-and-lifecycle.md)). During a
  rolling update the old Ready Pods remain, which is why section 5 still shows
  Endpoints. `kubectl get endpoints <SVC>` and `kubectl get pods --show-labels`
  separate the two in two commands.
- **`kubectl debug` ephemeral containers: the mechanism.** An ephemeral
  container is added to a **running** Pod through the Pod's
  `ephemeralcontainers` subresource. Nothing restarts and the workload's spec is
  unchanged. With `--target` it joins the target container's **PID namespace**,
  so you see its process tree and can read its `/proc` entries that the kernel
  allows. It shares the Pod's **network namespace**, so `localhost`, the Pod's
  DNS view and its NetworkPolicy view are the same. That is why it works for a
  distroless container: the tools arrive in a sidecar that can see the target's
  namespaces. `--copy-to` creates a **copy** of the Pod that you can change
  freely, which is the right tool when you need a different entrypoint rather
  than an observation.
- **Why PSA gates the debugger, and what inheritance does.** Admission
  ([Part 05 ch.02](../05-security/02-pod-security.md)) evaluates the Pod's
  ephemeral containers as it does its containers. The container's effective
  security context is its own fields plus anything it inherits from the Pod. A
  pod-level `runAsUser` therefore covers a debug container that sets none. The
  kubelet then checks that the effective user is not root, and the image's
  declared user matters only when neither the container nor the Pod sets a UID.
  The API reference for `runAsNonRoot` documents this check. Admission and the
  kubelet are separate gates, so an admitted container can still fail to start.
- **Node debugging is a different privilege.** The mechanism is described
  above. Because the node Pod asks for host namespaces and a `hostPath` mount,
  the `restricted` standard refuses it, and the baseline standard refuses host
  namespaces and `hostPath` as well ([Pod Security
  Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)).

## Production notes

> **In production: the alert must link to the runbook branch.** An alert that
> just says "catalog down" restarts the flailing this chapter eliminates. Wire
> each alert ([Part 06
> ch.01](../06-production-readiness/01-observability-metrics.md)) to the
> **specific decision-tree branch** and the relevant `kubectl describe`/`logs
> --previous`/`kubectl debug` commands, and for data loss to
> [`DR-RUNBOOK.md`](../examples/bookstore/operators/DR-RUNBOOK.md). The method
> is only fast if it's *attached to the page*, not in someone's head.

> **In production: `kubectl debug` is a privilege, and RBAC plus PSA gate
> it.** Creating ephemeral containers needs `pods/ephemeralcontainers`, and
> `pods/exec` is a separate grant. Many orgs scope both to on-call and SRE
> only ([Part 05 ch.01](../05-security/01-authn-authz-rbac.md)), because an
> ephemeral container with the right image is a powerful in-cluster foothold.
> In a `restricted` namespace, insist on the restricted profile with a pinned,
> non-root tool image, and for tooling that genuinely needs more, debug a copy
> in the same namespace rather than weakening the namespace.
>
> **Audit it.** Ephemeral containers leave a trace only if the audit policy
> names them. A rule on `pods` does not match subresources
> ([Auditing](https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/)), so
> the policy needs its own entry for `pods/ephemeralcontainers` and for
> `pods/exec`. A debug session in production is a security event, not a free
> action. The policy itself is
> [Part 05 ch.08](../05-security/08-audit-detection-and-incident-response.md) (audit).

> **In production: distroless means `kubectl debug` is the *only* in-Pod
> option, so design for it.** You cannot `exec sh` into `catalog`, `orders` or
> `payments-worker`, by design: a smaller attack surface ([Part 00
> ch.02](../00-foundations/02-containers-and-images.md)). Standardise a
> vetted, non-root debug image pinned by digest, allowed by policy, and make
> sure process-namespace sharing is acceptable in your threat model: the debug
> container can read the target's `/proc` entries that the kernel allows.
> Prefer fixing forward through the **declarative source** (Git, re-synced by
> [Part 07 ch.04](../07-delivery/04-gitops-argocd.md)) over a live `kubectl
> edit`. A live edit is exactly the drift GitOps self-heals away.

> **In production: node access is the most powerful debug primitive you
> have.** `kubectl debug node/<N> --profile=sysadmin` is the node window when
> SSH is closed. Keep it in a registered privileged namespace that holds
> nothing else, grant it to on-call only, and audit every use (section
> "Node-level debugging").

> **In production: the privileged exception and its remedy go together.**
> node-problem-detector needs a privileged namespace to read the kernel log, so
> that namespace is an exception ([Part 05
> ch.02](../05-security/02-pod-security.md)). Keep it for NPD alone, register
> it, and grant nothing else in it. NPD only reports. Wire a remedy to its
> conditions, either the platform's auto-repair or an operator. Without one,
> a condition such as `ReadonlyFilesystem=True` is a line that nobody acts on.

## Quick Reference

```sh
# THE METHOD: observe → describe(+Events) → logs(--previous) → debug → fix → verify
kubectl get pods -n bookstore                          # 1. observe (status)
kubectl describe pod -n bookstore <POD>                # 2. Events (pre-run fails)
kubectl logs -n bookstore <POD> --previous             # 3. crashed-container log
kubectl get endpoints <SVC> -n bookstore               #    no-Endpoints check
kubectl get pods -n bookstore --show-labels            #    selector vs labels

# DISTROLESS debug (catalog/orders/payments-worker: NEVER `exec ... sh`):
DBG='busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662'
kubectl debug -n bookstore <POD> --image="$DBG" --profile=restricted \
  -c debug --target=catalog -- sleep 600              # ephemeral container
kubectl exec -it -n bookstore <POD> -c debug -- sh    # a shell in it
kubectl debug -n bookstore <POD> --copy-to=<COPY-NAME> \
  --set-image=catalog="$DBG" --profile=restricted     # a copy, same namespace

# REVERT primitives used above (no canonical manifest is ever edited):
kubectl set image deploy/<D> <C>=<GOOD-IMAGE> -n bookstore
kubectl apply -f examples/bookstore/raw-manifests/10-catalog-deploy.yaml   # restores env
kubectl patch deploy/<D> -n bookstore --type=json -p='[…restore…]'


# NODE HEALTH (kind: docker exec <NODE> ...; a real node: ssh to it)
kubectl get node <NODE> -o jsonpath='{range .status.conditions[*]}{.type}={.status} reason={.reason}{"\n"}{end}'
kubectl get node <NODE> -o jsonpath='{range .spec.taints[*]}{.key}:{.effect}{" added "}{.timeAdded}{"\n"}{end}'
kubectl get lease <NODE> -n kube-node-lease -o jsonpath='lease renewed at {.spec.renewTime}{"\n"}'
kubectl get events -A --field-selector involvedObject.name="<NODE>",reason=NodeNotReady
kubectl get events -A --field-selector reason=KernelOops
```

Checklist:

- [ ] Followed the **method** (observe → isolate → hypothesize → test → fix →
      verify); used `describe`/**Events** for pre-run failures, `logs
      --previous` for crashes, not random commands
- [ ] Used the **per-symptom branch** (Pending, ImagePull, CrashLoop, OOM,
      Evicted, ConfigError, no-Endpoints, DNS, NetPol, PSA) for a deterministic
      path
- [ ] For **distroless** `catalog`/`orders`/`payments-worker`: `kubectl debug`
      with `--profile=restricted` and a non-root tool image, never `exec sh`;
      verified the shell-less reality once
- [ ] Never relaxed the namespace label to debug. Node debugging ran only in a
      registered privileged namespace, under on-call RBAC
- [ ] Any debug container in `bookstore` passes `restricted`; read the result
      back with `kubectl get pod -o yaml` rather than trusting the profile name
- [ ] Induced failures were imperative, each with an explicit revert; no
      `raw-manifests/*` edited; cluster verified back to known-good
- [ ] Fix forward via the declarative source (GitOps re-sync) over live
  `kubectl edit`; `kubectl debug` RBAC scoped and ephemeral containers audited
- [ ] node-problem-detector runs only in its own namespace, labelled
  privileged with audit and warn at `restricted`, and registered; its
  conditions and events were read, not assumed to act
- [ ] A NotReady node was diagnosed from the API (Ready, taints, Lease) before
  touching the node
- [ ] Test Pods that need fast failover set `tolerationSeconds` explicitly

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **A pod shows `Pending` for ten minutes. Without doing anything else, list
   the four most likely categories of root cause and the *one* `kubectl`
   command that distinguishes between them.**
    <details><summary>Show answer</summary>

    The four categories: (1) **No node fits** (insufficient CPU/memory, no node
    matches affinity/tolerations), (2) **PVC unbound** (the requested StorageClass
    has no provisioner or volume), (3) **Admission rejection** (PSA,
    ResourceQuota, webhook), (4) **Something other than scheduling**, such as a
    PVC that is still provisioning. One command: `kubectl describe pod <POD>`. The
    `Events:` section names which of these is blocking, with the specific reason.
    **Always `describe` first**; logs don't exist for a pod that hasn't started.

    </details>

2. **You run `kubectl exec -it catalog-xyz -- sh` to debug and it returns
   `exec: "sh": executable file not found in $PATH`. What changed about the
   Bookstore that made this fail, and what's the correct command?**
    <details><summary>Show answer</summary>

    catalog, orders and payments-worker run on **distroless** images
    (`gcr.io/distroless/static:nonroot`). By design they have no shell, no `ps`,
    no `curl`, nothing but the Go binary. That is a security feature ([Part 00
    ch.02](../00-foundations/02-containers-and-images.md)), not a bug. The correct
    approach is an **ephemeral container** that shares the Pod's process and
    network namespaces, with a tool image pinned by digest and a non-root user,
    admitted by `--profile=restricted`: `kubectl debug -n bookstore <POD>
    --image="$DBG" --profile=restricted -c debug --target=catalog -- sleep 600`,
    then `kubectl exec -it -n bookstore <POD> -c debug -- sh`.

    </details>

3. **A teammate runs `kubectl edit deployment catalog` at 2am to mitigate an
   outage by raising the CPU limit. Why is this almost always the wrong
   action, even when it "fixes" the symptom?**
    <details><summary>Show answer</summary>

    Three reasons: (1) **Drift**: the change isn't in Git, so the next Argo CD
    reconcile (or any future apply from Helm or Kustomize) erases it. With
    `selfHeal: true` the mitigation is gone within minutes. (2) **No audit trail
    that anyone reads**: the postmortem will be confused about what changed and
    when. (3) **It hides the root cause**: the symptom is silenced without finding
    the bug. The right path is to triage (perhaps a temporary replica scale
    through the proper API) **and** open a PR with the durable fix, so GitOps
    deploys it.

    </details>

4. **Hands-on extension: run `kubectl set image deploy/catalog
   catalog=bookstore/catalog:nonexistent -n bookstore`. Watch `kubectl get
   pods` and `kubectl describe pod`. Then revert. What does each phase look
   like?**
    <details><summary>What you should see</summary>

    The new ReplicaSet creates a Pod that goes to `ImagePullBackOff` or
    `ErrImagePull`. `kubectl describe pod` shows `Failed to pull image
    "bookstore/catalog:nonexistent"`. Because `maxUnavailable: 0`, the old Pods
    keep serving and the rollout stalls. `kubectl rollout status` times out
    instead of completing. Revert with `kubectl set image deploy/catalog
    catalog=bookstore/catalog:dev -n bookstore`. The new ReplicaSet pulls, scales
    up, and the broken one scales down. The cluster is back to known-good with no
    manifest edited.

    </details>

5. **The method is "observe → isolate → hypothesize → test → fix → verify".
   Which step do most engineers skip under incident pressure, and what is the
   consequence?**
    <details><summary>Show answer</summary>

    **Isolate.** They jump from "observe a 500" straight to "hypothesize the
    database is down", or to whatever they fixed last time. The consequence is
    thirty minutes spent on the wrong layer while the real failure is, say, a
    NetworkPolicy block or a PSA rejection on a sidecar. Isolation should be
    cheap: `kubectl get endpoints svc/catalog` (is the Service empty, or are the
    Pods?) takes five seconds and rules out half the tree.

    </details>

6. **Security question: the catalog Pod sets `runAsUser: 65532` at pod level,
   and a debug container there sets no UID. Why does that matter for
   admission, and what would change if the Pod had no pod-level `runAsUser`
   and the debug image runs as root?**
    <details><summary>Show answer</summary>

    The debug container inherits the pod-level UID, so its effective user is
    65532, which is non-root. Admission checks that `runAsNonRoot` is true, and
    the pod sets it, so the container is admitted. Now suppose the Pod had no
    pod-level `runAsUser`. Admission would still pass if `runAsNonRoot` is true,
    but the effective user would come from the image, which runs as root. The
    kubelet then refuses to start the container, because it runs as UID 0 under
    `runAsNonRoot`. The fix is a non-zero `runAsUser` on the debug container,
    merged in with `--custom`, and the namespace label stays where it is.

    </details>

7. **Security: why does node-problem-detector's namespace need `privileged`
   when it only reads a log?**
    <details><summary>Show answer</summary>

    Reading the log means mounting `/dev/kmsg` with a `hostPath` volume.
    Baseline and `restricted` both forbid `hostPath`, so the namespace must be
    `privileged`. The probes also showed that the container needs more than the
    mount. A privileged container that runs as a non-root user failed with
    `operation not permitted`, and so did a root container that is not
    privileged, even with `SYSLOG` added. Only the root, privileged container
    opened the device, on the runner's kernel. So the exception is broad in two
    fields, root and `privileged`, and narrow everywhere else: one read-only
    device, a digest-pinned image, a read-only root filesystem, and one
    DaemonSet in the namespace. The namespace is registered as `p08-03-npd`, and
    audit and warn stay at `restricted`, so anything extra still prints a
    warning.

    </details>

8. **A worker's kubelet stops at time 0. What does the API show at 10 s, 60 s
   and 90 s for a Pod with `tolerationSeconds: 20` and for a Pod with the
   default toleration? What is still running on the node?**
    <details><summary>Show answer</summary>

    At 10 s the node is still Ready, and both Pods are `Running` with no taints.
    At about 60 s Ready is `Unknown` with the reason `NodeStatusUnknown`, and the
    two `unreachable` taints are on the node. The taint has only just gone on,
    and the 20-second toleration is nearly used up, so that Pod is about to be
    evicted. The default Pod is still bound. At 90 s the 20-second Pod is
    `Terminating` and a replacement runs on another node, because its toleration
    ran out about 20 s after the taint. The default Pod is still bound, because
    its toleration lasts 300 s. On the node, both containers keep running, because
    the stopped kubelet cannot act on the deletion. The times come from one run
    and vary by a few seconds from run to run. In the lab the taints first
    showed at 47 s, and the 20-second Pod was not yet marked at 48 s and was
    `Terminating` by 67 s.

    </details>

9. **node-problem-detector sets `ReadonlyFilesystem=True` on a node, and
   Pods are still scheduled there. Is that a bug?**
    <details><summary>Show answer</summary>

    No. NPD reports the condition. It does not taint the node, cordon it or
    repair it. In the lab the injected line was only text, so the filesystem was
    still writable, and the node had no taint and was not unschedulable. For the
    node to stop receiving Pods, something has to read the condition and act on
    it, such as a remedy system or the platform's auto-repair.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.9: Observability** (turning
  signals into a diagnosis: the operational debugging posture, alert→runbook
  linkage, and how production teams isolate failures across layers).
- **Lukša, _Kubernetes in Action_ 2e**: the **debugging material across the
  Pod-lifecycle and Services chapters (ch.5/6 and ch.11)**: reading Pod
  status and Events, probes and Endpoints, and why a not-Ready Pod leaves a
  Service.
- Official: debug running Pods (ephemeral containers and `kubectl debug`)
  <https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/>,
  the debug-Pods task
  <https://kubernetes.io/docs/tasks/debug/debug-application/>, and
  troubleshooting Services
  <https://kubernetes.io/docs/tasks/debug/debug-application/debug-service/>.
- Official: the Pod Security Standards, which define the restricted and
  baseline controls the admission checks run against
  <https://kubernetes.io/docs/concepts/security/pod-security-standards/>, and
  the auditing guide for subresource rules
  <https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/>.
- Official: node-problem-detector, the README at v1.37.0 (problem API,
  exporter, the injection test and remedy systems)
  <https://github.com/kubernetes/node-problem-detector/blob/v1.37.0/README.md>
  and the Kubernetes task "Monitor Node Health"
  <https://kubernetes.io/docs/tasks/debug/debug-cluster/monitor-node-health/>.
- Official: the Ready condition and the grace period
  <https://kubernetes.io/docs/reference/node/node-status/>, node heartbeats,
  the node controller and eviction rate limits
  <https://kubernetes.io/docs/concepts/architecture/nodes/>, taint-based
  evictions
  <https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/#taint-based-evictions>,
  and the `deletionTimestamp` field
  <https://kubernetes.io/docs/reference/kubernetes-api/common-definitions/object-meta/>.
- Managed repair: GKE node auto-repair
  <https://docs.cloud.google.com/kubernetes-engine/docs/how-to/node-auto-repair>
  and the EKS node health and node repair pages
  <https://docs.aws.amazon.com/eks/latest/userguide/node-health.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/node-repair.html>.
- kind known issues, "Pod errors due to too many open files"
  <https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files>.
