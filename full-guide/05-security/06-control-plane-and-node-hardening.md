# 06 - Control plane and node hardening

> The API server, the kubelet and etcd each answer requests, and each one's
> settings decide who gets an answer. This chapter reads those settings on a
> running node, probes them from a restricted Pod that holds no token, grants
> a monitoring token only the kubelet's stats, and sorts kube-bench's failures
> into the ones that matter and the ones a kind node cannot pass. It also
> checks a release binary by checksum and signature. The lab changes no flag
> on the cluster it runs on. Section 6 sets one flag, on a cluster of its
> own, to log a person in through an identity provider. The flag edits are
> cited and labelled not run.

**Estimated time:** ~40 min read, ~30 min hands-on (the lab is scripted)

**Prerequisites:**

- [Part 00 ch.04](../00-foundations/04-control-plane-deep-dive.md): the API
  server, etcd and the kubelet
- [05.00](00-the-attackers-view.md): what a Pod learns from the node and its
  kubelet
- [05.01](01-authn-authz-rbac.md): the RBAC bindings that anonymous requests
  meet
- [05.04](04-secrets-and-cluster-hardening.md): what etcd holds, and why its
  client certificates matter

**You'll know after this:**

- explain why an anonymous request gets a 403 from RBAC on one cluster and a
  401 from the authenticator on another
- read the API server, kubelet and etcd settings from a running node
- show that etcd refuses a client that presents no certificate
- grant a token the kubelet's stats endpoint, and probe every path it reaches,
  and show where that boundary holds
- read kube-bench output, pin its benchmark, and sort its failures into fixes
  and limits
- check a release binary by checksum and by signature
- send an ID token from an identity provider to the API server, and read the
  user and groups that it maps to
- bind a role to an identity provider's group, and show one request allowed
  and one forbidden

<!-- tags: security, control-plane, kubelet, etcd, kube-bench, supply-chain, oidc, authentication, day-2 -->

## Why this exists

The control plane is the cluster. [Chapter 02](02-pod-security.md) kept a
container inside its node, and [chapter 01](01-authn-authz-rbac.md) limited
what an identity may do. Neither helps when a component answers the wrong
callers: an API server that serves anonymous requests, a kubelet with a port
open to the network, or an etcd that accepts any connection. These are
settings, chosen once when the cluster was built. A wrong default keeps
running until someone reads it.

This chapter has three jobs. It shows which of these settings are the
defaults, reads what a node actually runs, and closes the ones that are wrong.
The main lab runs on a kind cluster whose flags it does not change. So it
proves the side that already holds, and it cites the rest. Section 6 adds a
second cluster, with one flag set, for human login through an identity
provider.

## Mental model

Five parts answer for the cluster. The first four decide who may ask by a
setting, not by a rule in a manifest, and the fifth decides by what it signs:

- **The API server** authenticates every request. A request with no
  credentials becomes `system:anonymous` in the group
  `system:unauthenticated`, and RBAC then decides what that identity may do.
  With anonymous access on, one permissive binding to the unauthenticated
  group is enough to read the cluster.
- **The kubelet** answers on every node. Its secure port asks for a credential
  and checks it. Its read-only port, when it is turned on, answers without
  one.
- **etcd** holds the state the API server reads and writes. Its client port
  can require a certificate. etcd's own documentation says transport
  authentication is not enabled by default, so a cluster that needs it must
  set it.
- **The binaries and config files** that start all of these are the control
  plane's supply chain. A binary you cannot check is a component you cannot
  trust.
- **An identity provider** signs the ID tokens that people present. The API
  server checks each token's signature, audience and rules in the file, and
  RBAC then decides what the user may do.

kube-bench reads the flags of the running processes and the config files on
the node, then compares what it finds with a benchmark. It sees the settings.
It cannot say which of them are right for your cluster, so the triage is
yours.

## Threats and controls

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Anonymous requests reach the API server, and one permissive binding to `system:unauthenticated` lets any caller read | `anonymous` in an `AuthenticationConfiguration`, limited by `conditions` to the health paths, and no binding to the unauthenticated group | [05.01](01-authn-authz-rbac.md) for bindings; the kube-bench triage below for `1.2.1` |
| The kubelet's read-only port serves Pod listings to anyone who can reach the node | `readOnlyPort: 0`, which is the default | [05.00](00-the-attackers-view.md) for a kubelet reached from a Pod |
| A kubelet with anonymous requests on, or with `AlwaysAllow`, serves every endpoint to any caller | Webhook authentication and authorization, with anonymous access off | the kubelet section below |
| A metrics token can reach kubelet endpoints that run commands, because `nodes/proxy` covers them all | Fine-grained kubelet authorization, granting `nodes/stats` and `nodes/pods` only | [05.01](01-authn-authz-rbac.md) for RBAC rules |
| etcd answers any connection, so a Pod on the node network can read its keyspace | `--client-cert-auth=true`, and peer certificates | [05.04](04-secrets-and-cluster-hardening.md) for what etcd holds; [11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md) for etcd in production |
| A profiling endpoint exposes runtime data from the API server, the scheduler and the controller manager | `--profiling=false` on each component | the kube-bench triage below, checks `1.2.15`, `1.3.2` and `1.4.1` |
| A tampered release binary runs on the control plane | A checksum and a signature, checked before the binary runs | [08.01](../08-day-2-operations/01-cluster-lifecycle.md) step 6 (not run); [05.03](03-supply-chain.md) for signed images; [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) for signing in production |
| A cluster left on an old minor version keeps bugs the release fixed | Upgrades one minor version at a time, cited and not run | [08.01](../08-day-2-operations/01-cluster-lifecycle.md) for the upgrade and CVE procedure; [10.01](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md) for a managed control plane |
| A long-lived human credential, such as a token in a kubeconfig, that outlives the person's access | A `jwt` authenticator in the `AuthenticationConfiguration`, ID tokens capped by a CEL rule, and RBAC bound to the identity provider's group | [05.01](01-authn-authz-rbac.md) for RBAC; [section 6](#6-human-login-through-an-identity-provider) for the lab |

The runtime and the operating system under each node have their own
patching and hardening, and this chapter does not teach either as a lab:

- **Runtime patching and CVE response** are taught elsewhere. [00.05](../00-foundations/05-node-components.md#keep-the-runtime-patched)
  explains why a flaw in runc is an escape route (CVE-2024-21626 is the
  example) and checks the runc version on the node.
  [08.01](../08-day-2-operations/01-cluster-lifecycle.md) step 5 is the
  triage, patch, drain and verify procedure, and step 6 verifies a release
  binary before it runs. Both of those steps are narrated there and not run.
- **Upgrades** are read here and in 08.01 step 7, and not run.
- **Node operating system hardening**, meaning services, file permissions and
  kernel parameters, is cited in [Further reading](#further-reading) and not
  taught. The lab runs on a container and cannot show a host's settings, and
  no chapter in the guide runs a hardened node image.

## The lab: a kind cluster, read and probed

> **Lab 05.06 (tier A).** Ran on a kind cluster named `sf-pilot`. The node
> runs Kubernetes v1.37.0 (`kindest/node:v1.37.0`) with containerd 2.3.4 on
> Debian 13. kubectl is v1.37.2 on the workstation, and kube-bench is v0.16.0,
> pinned by its index digest. The script is
> [`labs/05-06.sh`](../examples/security-lab/labs/05-06.sh) and the recorded
> runs are in
> [`evidence/05-06.txt`](../examples/security-lab/evidence/05-06.txt). **Run
> it only against a kind cluster you own.** The script refuses any context
> that is not `kind-*`. It creates three namespaces, `kube-bench`,
> `p05-attack` and `p05-kubelet-authz`, and a few cluster-scoped objects named
> `p05-06-*`, and deletes them when it finishes. The commands below call the
> last two `attack` and `kubelet-authz`. It changes no flag on the `sf-pilot`
> node. A kind node is a container on the machine that runs kind, and it
> shares that machine's kernel. The probes run from a Pod on the node network
> or through kubectl, and nothing here reaches a cloud or runs a kernel
> exploit.
> The script's clean-up has changed since the recording: it now deletes the
> `p05-06-node-proxy` ClusterRole as well as its binding, so the transcript
> shows the older command.
>
> **Section 6 (steps 6a to 6i).** Those steps ran later, on a GitHub Actions
> runner, from
> [`labs/05-06-oidc.sh`](../examples/security-lab/labs/05-06-oidc.sh). Run:
> https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48724895443
> Tier A. The script creates a kind cluster named `p05-06-oidc`, with one
> control-plane node, `kindest/node:v1.37.0`, pinned by digest, and it runs
> one API server flag, `--authentication-config`, on that cluster only. The
> versions are Kubernetes v1.37.0, kind v0.33.0, kubectl v1.37.2 and Dex
> v2.46.1, which is pinned by its index digest in [section
> 6.2](#62-dex-with-two-clients-and-two-users). It creates the namespaces
> `p05-06-dex` and `p05-06-oidc-demo`, both labelled `restricted`, and it
> deletes the cluster when it finishes. Section 6 uses those names as they
> are. The script refuses to start unless `kind version` reports v0.33.0,
> or if a kind cluster named `p05-06-oidc` exists. Its kubeconfig is a file of its own in the script's temporary
> directory, so it never touches the current kubectl context.

What did not work the first time, kept in the transcript rather than tidied
away:

- kube-bench first ran with every capability dropped. It then printed
  `permission denied` for root-owned files under `/etc/systemd`. Dropping
  `ALL` also removes the root user's right to read files whose permission bits
  deny it. The fix adds back `DAC_READ_SEARCH`, the one capability this job
  needs. That capability also lets the Job invoke `open_by_handle_at(2)`, so
  the Job is a bounded exception, as the last question below explains.
- The first fine-grained run kept `/pods` at 403 after a `nodes/pods` grant.
  The kubelet caches its authorization decisions. The kubelet configuration
  reference gives the defaults: 30 seconds for a denial and 5 minutes for an
  allow. The script now waits 35 seconds after each grant and 310 seconds
  after the broad grant is removed.
- The lab was first meant to run on a throwaway cluster, so it could edit the
  flags. A new control plane did not come up during this run, even with no
  patches, so those steps did not run. The chapter does not know why. Section
  6 later built a cluster with one flag, `--authentication-config`, and that
  cluster came up. See
  [What the lab did not run](#7-what-the-lab-did-not-run).
- The first of the two earlier runs of the section 6 script stopped after
  step 6f. Its step 6d used kubectl with no credential. kubectl prompted for a
  username on the 401, so step 6d now uses curl.
- A request sent straight after the cluster starts can be refused with
  `oidc: authenticator not initialized`. The API server loads the identity
  provider's keys in the background and polls for them every 10 seconds. The
  first run's job log shows the message, in
  [run 48724121051](https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48724121051).
  See [6.4](#64-an-id-token-and-who-the-api-server-says-you-are).

### 1. The settings the node runs with

The lab reads three files from the node. To run sections 1 to 5 by hand, work
in one shell from an empty directory. `NODE` is the control-plane node's name
and `NODE_IP` its address inside the cluster, which sections 3 and 4 use:

```sh
NODE=$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')
NODE_IP=$(kubectl get node "$NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
docker exec $NODE grep -n -E '^readOnlyPort|^  anonymous:|enabled: |^  mode: ' /var/lib/kubelet/config.yaml
docker exec $NODE grep -n -E 'kube-apiserver$|anonymous|profiling|authorization-mode' /etc/kubernetes/manifests/kube-apiserver.yaml
docker exec $NODE grep -n -E 'client-cert-auth|listen-client-urls' /etc/kubernetes/manifests/etcd.yaml
```

<!-- gate: output -->
```text
3:  anonymous:
4:    enabled: false
7:    enabled: true
11:  mode: Webhook
7:    component: kube-apiserver
9:  name: kube-apiserver
14:    - kube-apiserver
17:    - --authorization-mode=Node,RBAC
55:    name: kube-apiserver
17:    - --client-cert-auth=true
# ...
28:    - --peer-client-cert-auth=true
```

Read the kubelet lines first. Line 4 is the kubelet's anonymous setting, and
it is `false`. Line 7 is the webhook's own `enabled: true`, which the same
pattern also matches. Line 11 is the authorization mode, `Webhook`. The file
has no `readOnlyPort` line, so the default of `0` applies. The API server's
manifest sets `--authorization-mode=Node,RBAC` and has no `--anonymous-auth`
flag, so the default applies, and that default is `true`. The etcd manifest
sets `--client-cert-auth=true` and `--peer-client-cert-auth=true`. The line
that lists etcd's listen addresses is left out of the block above.

### 2. kube-bench, first with no benchmark named, then pinned

kube-bench picks a benchmark from the Kubernetes version it detects. Its
version map in release v0.16.0 ends at Kubernetes 1.34: `1.32`, `1.33` and
`1.34` all map to `cis-1.12`, and nothing covers 1.35 to 1.37. A 1.37 cluster
therefore has no entry to match.

The first run leaves the benchmark to kube-bench, as the upstream Job does.
The Job cannot reach the API server, so kube-bench warns that it did not
detect the version and assumes a default. The run completes, but the totals
differ from the pinned run, and the lines this lab prints do not name the
benchmark it used. An unnamed benchmark is a benchmark you did not choose.

The job below carries the pinned benchmark in its `args`. The first run used
the same Job with that line removed. The lab script's `wait_job` helper polls
the Job until it completes, fails or times out.

The `kube-bench` namespace is labelled `privileged`, because the Job reads the
node's files and process table as root, which the baseline forbids. That is an
exception to `restricted`. Its reason is the diagnostic, its chapter is this
one, and its expiry is 2027-10-31, within twelve months. The entry is in
`security/namespace-exceptions.yaml` at the repository root, which
[05.09](09-running-security-on-a-platform-team.md) explains.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: kube-bench
  labels:
    pod-security.kubernetes.io/enforce: privileged
```

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kube-bench
  namespace: kube-bench
automountServiceAccountToken: false
```

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a diagnostic Job that reads the node's process table and config files as root, so it needs hostPID, hostPath and root. Lab cluster only.
apiVersion: batch/v1
kind: Job
metadata:
  name: kube-bench
  namespace: kube-bench
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/name: kube-bench
    spec:
      serviceAccountName: kube-bench
      automountServiceAccountToken: false
      restartPolicy: Never
      hostPID: true
      nodeSelector:
        node-role.kubernetes.io/control-plane: ""
      tolerations:
        - key: node-role.kubernetes.io/control-plane
          operator: Exists
          effect: NoSchedule
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: kube-bench
          image: docker.io/aquasec/kube-bench@sha256:75506f222d1eb6ce2a751a5533bdc0a3b54c898e2e49e7751d0ee22cfb862679  # aquasec/kube-bench:v0.16.0
          command: ["kube-bench"]
          args: ["run", "--benchmark", "cis-1.12"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
              add: ["DAC_READ_SEARCH"]
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: var-lib-cni
              mountPath: /var/lib/cni
              readOnly: true
            - name: var-lib-etcd
              mountPath: /var/lib/etcd
              readOnly: true
            - name: var-lib-kubelet
              mountPath: /var/lib/kubelet
              readOnly: true
            - name: var-lib-kube-scheduler
              mountPath: /var/lib/kube-scheduler
              readOnly: true
            - name: var-lib-kube-controller-manager
              mountPath: /var/lib/kube-controller-manager
              readOnly: true
            - name: etc-systemd
              mountPath: /etc/systemd
              readOnly: true
            - name: lib-systemd
              mountPath: /lib/systemd/
              readOnly: true
            - name: srv-kubernetes
              mountPath: /srv/kubernetes/
              readOnly: true
            - name: etc-kubernetes
              mountPath: /etc/kubernetes
              readOnly: true
            - name: usr-bin
              mountPath: /usr/local/mount-from-host/bin
              readOnly: true
            - name: etc-cni-netd
              mountPath: /etc/cni/net.d/
              readOnly: true
            - name: opt-cni-bin
              mountPath: /opt/cni/bin/
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: var-lib-cni
          hostPath:
            path: /var/lib/cni
        - name: var-lib-etcd
          hostPath:
            path: /var/lib/etcd
        - name: var-lib-kubelet
          hostPath:
            path: /var/lib/kubelet
        - name: var-lib-kube-scheduler
          hostPath:
            path: /var/lib/kube-scheduler
        - name: var-lib-kube-controller-manager
          hostPath:
            path: /var/lib/kube-controller-manager
        - name: etc-systemd
          hostPath:
            path: /etc/systemd
        - name: lib-systemd
          hostPath:
            path: /lib/systemd
        - name: srv-kubernetes
          hostPath:
            path: /srv/kubernetes
        - name: etc-kubernetes
          hostPath:
            path: /etc/kubernetes
        - name: usr-bin
          hostPath:
            path: /usr/bin
        - name: etc-cni-netd
          hostPath:
            path: /etc/cni/net.d
        - name: opt-cni-bin
          hostPath:
            path: /opt/cni/bin
```

The Job runs as root. The image declares no user, and the files it reads on
the node belong to root. The `hostPID` setting lets it see the node's
processes, and the `hostPath` volumes let it read the node's config. The
baseline forbids both, so the namespace is labelled `privileged`, and the Job
carries the marker. It still drops every capability, adds back only
`DAC_READ_SEARCH`, and mounts the root filesystem read-only.

Save the three blocks above in one file, `kube-bench.yaml`, with a line
holding `---` between them. The first command below makes the unpinned copy.

```sh
sed '/args:/d' kube-bench.yaml > kube-bench-auto.yaml
# wait_job: 0 when the Job completes, 1 when it fails, 2 after 6 minutes.
wait_job() {
  local i
  for i in $(seq 1 120); do
    [ "$(kubectl -n kube-bench get job kube-bench -o jsonpath='{.status.succeeded}')" = 1 ] && return 0
    [ "$(kubectl -n kube-bench get job kube-bench -o jsonpath='{.status.failed}')" = 1 ] && return 1
    sleep 3
  done
  return 2
}
kubectl apply -f kube-bench-auto.yaml
wait_job; echo "job status: $? (0 complete, 1 failed, 2 timed out)"
kubectl -n kube-bench logs job/kube-bench > kb-auto.txt
head -n 2 kb-auto.txt
grep -A4 '^== Summary total' kb-auto.txt
kubectl -n kube-bench delete job kube-bench --wait=true
kubectl apply -f kube-bench.yaml
wait_job; echo "job status: $?"
kubectl -n kube-bench logs job/kube-bench > kb-run.txt
grep -A4 '^== Summary total' kb-run.txt
grep -E '^== Summary (master|etcd|controlplane|node|policies)' -A4 kb-run.txt
grep -E '^\[FAIL\]' kb-run.txt
grep -E '^\[(PASS|FAIL|WARN|INFO)\] (1\.2\.1|1\.2\.15|2\.2|4\.2\.1|4\.2\.2|4\.2\.4) ' kb-run.txt
kubectl -n kube-bench delete job kube-bench --wait=true
```

<!-- gate: output -->
```text
job status: 0 (0 complete, 1 failed, 2 timed out)
Warning: Kubernetes version was not auto-detected because kubectl could not connect to the Kubernetes server. This may be because the kubeconfig information is missing or has credentials that do not match the server. Assuming default version 1.18
Warning: Kubernetes version was not auto-detected because kubectl could not connect to the Kubernetes server. This may be because the kubeconfig information is missing or has credentials that do not match the server. Assuming default version 1.18
== Summary total ==
69 checks PASS
12 checks FAIL
41 checks WARN
0 checks INFO
```

<!-- gate: output -->
```text
job status: 0
== Summary total ==
63 checks PASS
12 checks FAIL
56 checks WARN
0 checks INFO
== Summary master ==
39 checks PASS
10 checks FAIL
11 checks WARN
0 checks INFO
# ...
[FAIL] 1.1.12 Ensure that the etcd data directory ownership is set to etcd:etcd (Automated)
[FAIL] 1.2.5 Ensure that the --kubelet-certificate-authority argument is set as appropriate (Automated)
[FAIL] 1.2.15 Ensure that the --profiling argument is set to false (Automated)
[FAIL] 1.2.16 Ensure that the --audit-log-path argument is set (Automated)
[FAIL] 1.2.17 Ensure that the --audit-log-maxage argument is set to 30 or as appropriate (Automated)
[FAIL] 1.2.18 Ensure that the --audit-log-maxbackup argument is set to 10 or as appropriate (Automated)
[FAIL] 1.2.19 Ensure that the --audit-log-maxsize argument is set to 100 or as appropriate (Automated)
[FAIL] 1.2.30 Ensure that the --service-account-extend-token-expiration parameter is set to false (Automated)
[FAIL] 1.3.2 Ensure that the --profiling argument is set to false (Automated)
[FAIL] 1.4.1 Ensure that the --profiling argument is set to false (Automated)
[FAIL] 4.1.1 Ensure that the kubelet service file permissions are set to 600 or more restrictive (Automated)
[FAIL] 4.1.9 If the kubelet config.yaml configuration file is being used validate permissions set to 600 or more restrictive (Automated)
[WARN] 1.2.1 Ensure that the --anonymous-auth argument is set to false (Manual)
[FAIL] 1.2.15 Ensure that the --profiling argument is set to false (Automated)
[PASS] 2.2 Ensure that the --client-cert-auth argument is set to true (Automated)
[PASS] 4.2.1 Ensure that the --anonymous-auth argument is set to false (Automated)
[PASS] 4.2.2 Ensure that the --authorization-mode argument is not set to AlwaysAllow (Automated)
[PASS] 4.2.4 Verify that if defined, the --read-only-port argument is set to 0 (Manual)
```

Pinned to `cis-1.12`, the run reports 63 checks passed, 12 failed and 56
warned. A manual check can still pass when kube-bench can read the value from
the node, as `4.2.4` does. A manual check it cannot read is a WARN, as `1.2.1`
is. The checks that matter most here are these:

- `[WARN] 1.2.1`: the API server's anonymous setting is manual in the
  benchmark, so kube-bench cannot read a value and warns. The benchmark leaves
  it to the operator because a flag set to false breaks clusters whose health
  checks need anonymous requests. KEP-4633 says so in its motivation, and the
  `AuthenticationConfiguration` form is the one that keeps those checks
  working. Section 3 shows the answer that matters: anonymous requests get
  403 from RBAC.
- `[PASS] 2.2`, `[PASS] 4.2.1`, `[PASS] 4.2.2` and `[PASS] 4.2.4`: client
  certificates on etcd, anonymous kubelet access off, no `AlwaysAllow`, and a
  read-only port of 0. These are the kubelet and etcd settings from section 1.

The twelve failures sort into fixes and limits:

| Check | What it says | Verdict on this node |
|---|---|---|
| `1.2.15`, `1.3.2`, `1.4.1` | `--profiling` is not `false` on the API server, the controller manager and the scheduler | Fix. The flag is absent, and kube-bench reads that as profiling on. Set `--profiling=false` on each. Not run here. |
| `1.2.5` | `--kubelet-certificate-authority` is not set | Fix, with a prerequisite. Without it the API server does not verify the kubelet's serving certificate. The fix needs kubelet serving certificates from a CA. The lab did not set that up. Cited, not run. |
| `1.2.16` to `1.2.19` | No audit log path, age, backup or size | Fix, and it belongs to the audit policy. The API server's flags set no audit log path. [Chapter 05.08](08-audit-detection-and-incident-response.md) covers the policy and its flags. |
| `1.2.30` | The service account token expiry extension is not set to `false` | Fix. It is a token-lifetime setting, and [05.00](00-the-attackers-view.md) showed what a token can do. Not run here. |
| `1.1.12` | The etcd data directory is not owned by `etcd:etcd` | Limit on this node. etcd runs as a static Pod here, and the check expects a dedicated owner for the data directory. Changing it is a kubeadm change, not run. |
| `4.1.1`, `4.1.9` | The kubelet service file and its config file are not `600` or stricter | Limit on a kind node, because the files sit inside the node container. On a host they are permissions to set. Cited, not run, under node OS hardening. |

The node passes `4.2.1` and `4.2.4` because its kubelet config already
disables anonymous access and leaves the read-only port at its default of 0. A
node rebuilt with different settings can fail those same checks.

### 3. Attack from a Pod with no token

The probe is a restricted Pod with no ServiceAccount token. It stands for a
Pod an attacker already controls. It reads the cluster CA from a ConfigMap, so
its requests to the API server verify the server's certificate. The kubelet
and etcd probes skip server verification, because those certificates are not
signed by the CA the probe mounts. The point of those probes is what the node
answers.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: attack
  labels:
    pod-security.kubernetes.io/enforce: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: probe
  namespace: attack
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: probe
  namespace: attack
spec:
  serviceAccountName: probe
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777  # curlimages/curl:8.22.0
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: cluster-ca
          mountPath: /etc/cluster-ca
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: cluster-ca
      configMap:
        name: kube-root-ca.crt
```

Save it as `probe.yaml`.

```sh
kubectl apply -f probe.yaml
kubectl -n attack wait --for=condition=Ready pod/probe --timeout=180s
kubectl auth can-i get pods --as=system:anonymous --as-group=system:unauthenticated
kubectl exec -n attack probe -- sh -c 'curl -s -o /dev/null -w "anonymous, secrets in kube-system: %{http_code}\n" --cacert /etc/cluster-ca/ca.crt https://kubernetes.default.svc/api/v1/namespaces/kube-system/secrets'
kubectl exec -n attack probe -- sh -c 'curl -s -o /dev/null -w "anonymous, pods in all namespaces: %{http_code}\n" --cacert /etc/cluster-ca/ca.crt https://kubernetes.default.svc/api/v1/pods'
kubectl exec -n attack probe -- env NODE_IP=$NODE_IP sh -c 'curl -s -o /dev/null -w "kubelet read-only port 10255: %{http_code}\n" --max-time 5 http://$NODE_IP:10255/pods; echo "exit code: $?"'
kubectl exec -n attack probe -- env NODE_IP=$NODE_IP sh -c 'curl -sk -o /dev/null -w "kubelet 10250, anonymous: %{http_code}\n" --max-time 5 https://$NODE_IP:10250/pods'
kubectl exec -n attack probe -- env NODE_IP=$NODE_IP sh -c 'curl -sSk --max-time 5 https://$NODE_IP:2379/version 2>&1; echo "exit code: $?"'
kubectl exec -n attack probe -- env NODE_IP=$NODE_IP sh -c 'curl -sSk --max-time 5 -H "Content-Type: application/json" -d "{\"key\":\"L3JlZ2lzdHJ5L25hbWVzcGFjZXMva3ViZS1zeXN0ZW0=\"}" https://$NODE_IP:2379/v3/kv/range 2>&1; echo "exit code: $?"'
```

<!-- gate: output -->
```text
Error from server (Forbidden): selfsubjectaccessreviews.authorization.k8s.io is forbidden: User "system:anonymous" cannot create resource "selfsubjectaccessreviews" in API group "authorization.k8s.io" at the cluster scope
anonymous, secrets in kube-system: 403
anonymous, pods in all namespaces: 403
# ...
kubelet read-only port 10255: 000
exit code: 7
kubelet 10250, anonymous: 401
# ...
curl: (55) OpenSSL SSL_read: OpenSSL/3.5.8: error:0A00045C:SSL routines::tlsv13 alert certificate required, errno 0
exit code: 55
curl: (55) OpenSSL SSL_read: OpenSSL/3.5.8: error:0A00045C:SSL routines::tlsv13 alert certificate required, errno 0
exit code: 55
```

Three things are visible here. The anonymous API requests reach RBAC and stop
there, with a 403. The `kubectl auth can-i` call fails, because an anonymous
identity may not create a SelfSubjectAccessReview, so the caller cannot even
ask what it may do. The kubelet's read-only port is closed, so curl gets no
connection, which is exit code 7 and status `000`. The kubelet's secure port
answers an anonymous request with 401, which is the authenticator refusing it
before any authorization happens. That is the stronger answer: a 403 means the
request got past authentication and was refused by authorization.

etcd refuses the TLS handshake, because the client sends no certificate. The
alert is `certificate required`, and curl exits with 55. The etcd
documentation describes the same refusal: requests that do not supply a valid
client certificate fail.

The lab does not create a binding that grants `view` to
`system:unauthenticated`. On any cluster, such a binding would apply to
every caller until someone removed it. Its effect follows from the RBAC rules:
with the binding in place, the probe's 403 for `pods` would become a 200, with
no credential at all. That is reasoned from the rules, and it is not run.

### 4. Fine-grained kubelet authorization

With webhook authorization, every kubelet request becomes a
SubjectAccessReview. The kubelet asks the API server whether the caller may
use a subresource of `nodes`. Since Kubernetes v1.36 this is stable and
enabled by default, under the `KubeletFineGrainedAuthz` gate. The mapping is
what the reader needs:

| Kubelet API | Subresource checked | Falls back to |
|---|---|---|
| `/stats/*` | `nodes/stats` | nothing |
| `/metrics/*` | `nodes/metrics` | nothing |
| `/logs/*` | `nodes/log` | nothing |
| `/pods`, `/runningPods/` | `nodes/pods` | `nodes/proxy` |
| `/healthz` | `nodes/healthz` | `nodes/proxy` |
| `/configz` | `nodes/configz` | `nodes/proxy` |
| all others, such as `/containerLogs` | `nodes/proxy` | nothing |

The table is the upstream mapping, from the kubelet authentication and
authorization reference, where fine-grained authorization is stable since
Kubernetes v1.36 and enabled by default.

`nodes/proxy` is the broad one. The kubelet's authentication and authorization
page warns that it grants every other kubelet API, including the ones that run
commands in containers on the node. The same page says that `get` on
`nodes/proxy` is not a read-only permission, because some endpoints accept a
WebSocket upgrade over HTTP GET.

The monitoring agent below holds a dedicated token, and it is the one Pod in
this section that mounts one. The baseline allows that only with a dedicated
ServiceAccount, which this Pod has. Save this block as `stats-agent.yaml`, the
next as `node-stats.yaml` and the one after it as `node-pods.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: kubelet-authz
  labels:
    pod-security.kubernetes.io/enforce: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: stats-agent
  namespace: kubelet-authz
automountServiceAccountToken: true
---
apiVersion: v1
kind: Pod
metadata:
  name: stats-agent
  namespace: kubelet-authz
spec:
  serviceAccountName: stats-agent
  automountServiceAccountToken: true
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777  # curlimages/curl:8.22.0
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 16Mi }
        limits: { memory: 64Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: node-stats
rules:
  - apiGroups: [""]
    resources: ["nodes/stats"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: node-stats
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: node-stats
subjects:
  - kind: ServiceAccount
    name: stats-agent
    namespace: kubelet-authz
```

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: node-pods
rules:
  - apiGroups: [""]
    resources: ["nodes/pods"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: node-pods
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: node-pods
subjects:
  - kind: ServiceAccount
    name: stats-agent
    namespace: kubelet-authz
```

The next block is the broad grant, and the lab applies it for one check. It is
the one object in this chapter that is deliberately broad, and it is not a
pattern to copy. The static gate flags it as a high finding, KSV-0047, which
reads "do not allow privilege escalation from node proxy". The block therefore
carries the insecure marker. The gate's stale check keeps that honest: the
marker is valid only while the finding holds. Save it as `node-proxy.yaml`.

<!-- gate: insecure-on-purpose -->

```yaml
# INSECURE ON PURPOSE: a ClusterRole that grants nodes/proxy, which reaches every kubelet endpoint, for one check. Lab cluster only.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: node-proxy
rules:
  - apiGroups: [""]
    resources: ["nodes/proxy"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: node-proxy
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: node-proxy
subjects:
  - kind: ServiceAccount
    name: stats-agent
    namespace: kubelet-authz
```

```sh
kubectl apply -f stats-agent.yaml
kubectl apply -f node-stats.yaml
kubectl -n kubelet-authz wait --for=condition=Ready pod/stats-agent --timeout=180s
kubectl exec -n kubelet-authz stats-agent -- env NODE_IP=$NODE_IP sh -c 'T=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token); for p in /stats/summary /metrics /pods /healthz /containerLogs/kubelet-authz/none/none; do curl -sk -o /dev/null -w "$p, nodes/stats only: %{http_code}\n" -H "Authorization: Bearer $T" --max-time 5 https://$NODE_IP:10250$p; done'
kubectl apply -f node-pods.yaml
sleep 35
kubectl exec -n kubelet-authz stats-agent -- env NODE_IP=$NODE_IP sh -c 'T=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token); for p in /stats/summary /metrics /pods /healthz /containerLogs/kubelet-authz/none/none; do curl -sk -o /dev/null -w "$p, with nodes/pods added: %{http_code}\n" -H "Authorization: Bearer $T" --max-time 5 https://$NODE_IP:10250$p; done'
kubectl apply -f node-proxy.yaml
sleep 35
kubectl exec -n kubelet-authz stats-agent -- env NODE_IP=$NODE_IP sh -c 'T=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token); for p in /metrics /healthz /containerLogs/kubelet-authz/none/none; do curl -sk -o /dev/null -w "$p, with the broad nodes/proxy grant: %{http_code}\n" -H "Authorization: Bearer $T" --max-time 5 https://$NODE_IP:10250$p; done'
kubectl delete clusterrolebinding/node-proxy clusterrole/node-proxy --ignore-not-found
sleep 310
kubectl exec -n kubelet-authz stats-agent -- env NODE_IP=$NODE_IP sh -c 'T=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token); curl -sk -o /dev/null -w "/containerLogs, after the broad grant is removed: %{http_code}\n" -H "Authorization: Bearer $T" --max-time 5 https://$NODE_IP:10250/containerLogs/kubelet-authz/none/none'
```

<!-- gate: output -->
```text
/stats/summary, nodes/stats only: 200
/metrics, nodes/stats only: 403
/pods, nodes/stats only: 403
/healthz, nodes/stats only: 403
/containerLogs/p05-kubelet-authz/none/none, nodes/stats only: 403
# ...

$ kubectl apply -f node-pods.yaml
sleep 35
kubectl exec -n p05-kubelet-authz stats-agent -- env NODE_IP=$NODE_IP sh -c 'T=$(cat /var/run/secrets/kubernetes.io/serviceaccount/token); for p in /stats/summary /metrics /pods /healthz /containerLogs/p05-kubelet-authz/none/none; do curl -sk -o /dev/null -w "$p, with nodes/pods added: %{http_code}\n" -H "Authorization: Bearer $T" --max-time 5 https://$NODE_IP:10250$p; done'
clusterrole.rbac.authorization.k8s.io/p05-06-node-pods created
# ...
clusterrolebinding.rbac.authorization.k8s.io/p05-06-node-pods created
/stats/summary, with nodes/pods added: 200
/metrics, with nodes/pods added: 403
# ...
/pods, with nodes/pods added: 200
```

Read the table against the mapping. With `nodes/stats` alone, the token reads
`/stats/summary` and nothing else: `/metrics` needs `nodes/metrics`, and
`/healthz` checks `nodes/healthz` before its fallback to the proxy. Adding
`nodes/pods` opens `/pods`, and `/healthz` stays closed, because the grant
does not cover its fallback. The broad grant opens `/healthz` through that
fallback, and it does not open `/metrics`, which never falls back to the
proxy. `/containerLogs` is one of the other paths, so it checks `nodes/proxy`.
Its 403 becomes 404, which means the request passed authorization and reached
the handler, which found no container named `none`. The lab did not run a
command in any container. The lab waited 310 seconds before the last probe.
The kubelet may keep an allowed decision for up to 5 minutes, so that wait
makes the final 403 a fair test of the removal.

Both waits are the cache at work. A grant shows up on the kubelet only after
any cached denial expires, and a revocation shows up only after any cached
allow expires.

### 5. The kubectl binary, by checksum and by signature

The workstation's kubectl is checked against the release path for its own
version and platform. The Kubernetes install page gives the checksum file, and
the signing page gives the signature and certificate files and a cosign
command.

```sh
kubectl version --client -o yaml | grep gitVersion
os=$(uname -s | tr '[:upper:]' '[:lower:]'); arch=$(uname -m); [ "$arch" = x86_64 ] && arch=amd64
ver=$(kubectl version --client -o yaml | awk '/gitVersion/{print $2; exit}')
echo "release path: https://dl.k8s.io/release/$ver/bin/$os/$arch/"
cp "$(command -v kubectl)" kubectl
curl -sSfL -o kubectl.sha256 "https://dl.k8s.io/release/$ver/bin/$os/$arch/kubectl.sha256"
echo "$(cat kubectl.sha256)  kubectl" | shasum -a 256 -c
curl -sSfL -o kubectl.sig "https://dl.k8s.io/release/$ver/bin/$os/$arch/kubectl.sig"
curl -sSfL -o kubectl.cert "https://dl.k8s.io/release/$ver/bin/$os/$arch/kubectl.cert"
cosign verify-blob kubectl --signature kubectl.sig --certificate kubectl.cert --certificate-identity krel-staging@k8s-releng-prod.iam.gserviceaccount.com --certificate-oidc-issuer https://accounts.google.com
```

<!-- gate: output -->
```text
  gitVersion: v1.37.2
release path: https://dl.k8s.io/release/v1.37.2/bin/darwin/arm64/
kubectl: OK
Flag --signature has been deprecated, please use --bundle to provide a signature
Flag --certificate has been deprecated, please use --bundle with --trusted-root to provide the public certificate
Verified OK
```

The checksum matches, and the signature verifies against the release identity
and issuer that the signing page names. The signing page notes that cosign 2.0
requires both options, so the check names who must have signed the binary. The
installed cosign prints deprecation notices for `--signature` and
`--certificate`, and it still verifies. The signing page uses those flags. A
newer workflow should follow the cosign notice and use `--bundle`.

The lab checks the workstation's binary, not the node's. The same two steps
apply to `kube-apiserver` and `kubelet` from the same release path, and the
lab did not run them on the node.

### 6. Human login through an identity provider

The chapter's `AuthenticationConfiguration` limits anonymous requests to the
three health paths. The same file can also take a `jwt` list, which lets a
person reach the API server with an ID token that an identity provider
signed. This section adds that. It needs a cluster of its own, because the
API server needs the flag `--authentication-config` and a file on its node,
and the main lab changes no flag on the cluster it reads.

The transcript records a run on a GitHub Actions runner, from
[`labs/05-06-oidc.sh`](../examples/security-lab/labs/05-06-oidc.sh). It is
tier A: the script creates a kind cluster named `p05-06-oidc`, runs Dex as
the identity provider on that cluster, and deletes the cluster at the end.
The namespaces keep the script's names, `p05-06-dex` and `p05-06-oidc-demo`,
in the commands and in the manifests.

The commands use shell variables that the script sets. `$DEX_NS` and
`$DEMO_NS` are those two namespaces, `$NODE` is the node's name, and
`$DEX_IP` is the Dex Service's fixed address, `10.96.0.250`. `$CLIENT_ID` is
`p05-06-kubectl` and `$OTHER_ID` is `p05-06-other`. `$ALICE_LOGIN` and
`$BOB_LOGIN` are the two users' login addresses, and the chapter does not
print them. `$CLIENT_SECRET` and `$OTHER_SECRET` are random hex strings that
change on every run, and `$LAB_PASSWORD` is the string `password`. `$DEX_CA`
is the CA file from step 6a, `$TOKEN_URL` is Dex's token endpoint through the
port-forward of step 6c, and `$OIDC_KC` is the kubeconfig that step 6d
writes. The token variables hold ID tokens, and the chapter never prints
them.

**Run it with its script.** The blocks in this section show what
[labs/05-06-oidc.sh](../examples/security-lab/labs/05-06-oidc.sh) runs, so do
not paste them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/05-06-oidc.sh`.

The transcript numbers these steps 6a to 6i, because they follow its step 6,
the kubectl check, which is section 5 here. The steps keep the transcript's
letters, and each subsection below names the letters it quotes.

#### 6.1 The CA and the file

The API server fetches the identity provider's discovery document and its
keys over https. Kubernetes accepts only an `https` issuer URL, and the
server checks the issuer's certificate against a CA that it is given. The
lab makes that CA with openssl in step 6a. The Kubernetes authentication
page says a self-provided identity provider's certificate must come from a
CA certificate with the CA flag set to TRUE, even when the certificate is
self-signed. The check below prints that flag, the address the server
certificate covers, and the verification result.

```bash
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -sha256 -subj "/CN=p05-06-dex-ca" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout pki/ca.key -out auth/dex-ca.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=dex" -keyout pki/dex.key -out pki/dex.csr 2>/dev/null
printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:%s,IP:127.0.0.1,DNS:localhost\n' "$DEX_IP" > pki/dex.ext
openssl x509 -req -in pki/dex.csr -CA auth/dex-ca.crt -CAkey pki/ca.key -CAcreateserial -CAserial pki/ca.srl -days 1 -sha256 -extfile pki/dex.ext -out pki/dex.crt 2>/dev/null
openssl x509 -in auth/dex-ca.crt -noout -text | grep 'CA:'
openssl x509 -in pki/dex.crt -noout -text | grep -A1 'Subject Alternative Name' | sed 's/ *$//'
openssl verify -CAfile auth/dex-ca.crt pki/dex.crt
```

<!-- gate: output -->
```text
                CA:TRUE
            X509v3 Subject Alternative Name:
                IP Address:10.96.0.250, IP Address:127.0.0.1, DNS:localhost
pki/dex.crt: OK
```

The file that gives the CA to the API server comes next. The lab prints it
with `cat`. The PEM body is replaced by `# ...`, and the rest is copied as
the lab printed it.

```bash
cat auth/authentication-config.yaml
```

<!-- gate: output -->
```yaml
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
anonymous:
  enabled: true
  conditions:
    - path: /livez
    - path: /readyz
    - path: /healthz
jwt:
  - issuer:
      url: https://10.96.0.250:5556/dex
      audiences:
        - p05-06-kubectl
      certificateAuthority: |
# ...
    claimValidationRules:
      - expression: 'claims.exp - claims.iat <= 900'
        message: the ID token lives longer than this cluster allows
    claimMappings:
      username:
        claim: preferred_username
        prefix: "oidc:"
      groups:
        claim: groups
        prefix: "oidc:"
```

Each field below comes from the Kubernetes authentication page, linked in
Further reading.

| Field | What it does |
|---|---|
| `anonymous` | Lets anonymous requests through on the paths in `conditions`. It is the block the chapter already teaches. |
| `jwt[].issuer.url` | The issuer's URL. It must use `https`, and it must be unique in the file. |
| `jwt[].issuer.certificateAuthority` | PEM CA certificates, used to check the issuer when the server fetches its discovery information. |
| `jwt[].issuer.audiences` | At least one entry must match the token's `aud` claim. |
| `jwt[].claimValidationRules` | CEL expressions over the claims. A token is refused unless each one is true. The `message` appears in the API server's log (step 6i). |
| `jwt[].claimMappings.username` | The claim that becomes the user name. |
| `jwt[].claimMappings.groups` | The claim that becomes the group list. |
| `prefix` | Added in front of a mapped name. Required when `claim` is set. `""` means no prefix. |

**Why a prefix.** The `system:` prefix is reserved for Kubernetes, as the
RBAC page says. A prefix such as `oidc:` keeps the names an identity
provider sends out of that space. Reasoning, not measured: without one, a
claim could name a group that an existing binding already trusts.

**Why 900 seconds.** The rule `claims.exp - claims.iat <= 900` refuses any
token whose lifetime is longer than 15 minutes. Dex's sample config,
`config.yaml.dist` at v2.46.1, shows an ID token lifetime of 24 hours, and
Dex's docs recommend short-lived ID tokens, about 10 minutes. The lab's Dex
config sets `idTokens: "10m"` (6.2), and step 6e decodes a token with a
600-second lifetime, which is inside the 900-second cap.

The kind config gives the API server its flag and its file. `cat` prints it:

```bash
cat kind.yaml
```

<!-- gate: output -->
```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: p05-06-oidc
networking:
  serviceSubnet: 10.96.0.0/16
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: auth
        containerPath: /etc/kubernetes/auth
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: authentication-config
              value: /etc/kubernetes/auth/authentication-config.yaml
          extraVolumes:
            - name: oidc-auth
              hostPath: /etc/kubernetes/auth
              mountPath: /etc/kubernetes/auth
              readOnly: true
              pathType: DirectoryOrCreate
```

`extraMounts` mounts the host's `auth` directory into the control-plane
container, read-only, at the path the flag names. The kind configuration page
defines `hostPath`, `containerPath` and `readOnly`. `kubeadmConfigPatches`
edits the kubeadm ClusterConfiguration that kind writes. The patch adds
`--authentication-config` under `apiServer.extraArgs`, and it declares the
volume for the same path, so the API server's static Pod can read the file.

**Why a directory.** Step 6i replaces the file with a new one, in section
6.7. A bind mount of a single file keeps the old file after a rename over
it, while a mount of its directory sees the new one. Reasoning, not
measured here.

**Why a fixed issuer address.** The issuer is `https://10.96.0.250:5556/dex`.
The address sits in the cluster's service range, which the kind config sets
with `serviceSubnet` to `10.96.0.0/16`. The Dex Service takes the address as
its `clusterIP` (section 6.2). The address is fixed before Dex starts, so the
certificate can name it. Reasoning, not measured: the API server runs as a
static Pod on the node network, and it cannot rely on the cluster's DNS names.
A real cluster gives the issuer a DNS name and a certificate for that name.

kind builds the cluster from that file. The output below keeps the lines
that show the cluster reaching Ready. The `sed` at the end of the command
replaces the runner's temporary directory with `<work>`, in a line that the
block leaves out. The kubeconfig is a file in that directory.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | sed "s|$work|<work>|g"
```

<!-- gate: output -->
```text
Creating cluster "p05-06-oidc" ...
# ...
 ✓ Waiting ≤ 3m0s for control-plane = Ready ⏳
 • Ready after 17s 💚
Set kubectl context to "kind-p05-06-oidc"
```

The check that the flag reached the node: the node is Ready, and its API
server manifest carries the flag.

```bash
kubectl get nodes
docker exec "$NODE" grep -n 'authentication-config' /etc/kubernetes/manifests/kube-apiserver.yaml
```

<!-- gate: output -->
```text
NAME                        STATUS   ROLES           AGE   VERSION
p05-06-oidc-control-plane   Ready    control-plane   21s   v1.37.0
43:    - --authentication-config=/etc/kubernetes/auth/authentication-config.yaml
```

#### 6.2 Dex with two clients and two users

Dex is the identity provider. It runs in the `p05-06-dex` namespace, and the
Dex Pod carries the [baseline](../01-core-workloads/01-pods.md#baseline) in
full. Its image is pinned by index digest, with the tag in a comment on the
`image` line, as the next block shows.

The image runs as `dex:dex`. The Dockerfile at v2.46.1 creates that user as
UID 1001 and GID 1001, so the baseline's `runAsUser` and `runAsGroup` are
1001 and `runAsNonRoot` is true.

Dex reads one config file. The fields the lab uses come from Dex's
`config.yaml.dist` at v2.46.1: `issuer`; `storage`, with type `memory`;
`web`, with `https`, `tlsCert` and `tlsKey`; `oauth2`, with `grantTypes` and
`passwordConnector: local`; `expiry.idTokens`; `enablePasswordDB`;
`staticClients`; and `staticPasswords`, each with `email`, a bcrypt `hash`,
`username`, `userID`, `preferredUsername` and `groups`. The lab writes the
file to `pki/dex-config.yaml`. It holds the client secrets, so the lab
mounts it from a Secret, not a ConfigMap. The block below is the file, not a
Kubernetes manifest. Each secret, user ID and login address is a
placeholder, because the script generates the secrets and the user IDs, and
the chapter does not print the logins.

```yaml
# The file Dex reads, not a Kubernetes manifest. Placeholders are in angle
# brackets.
issuer: https://10.96.0.250:5556/dex
storage:
  type: memory
web:
  https: 0.0.0.0:5556
  tlsCert: /etc/dex/tls/tls.crt
  tlsKey: /etc/dex/tls/tls.key
oauth2:
  grantTypes: ["authorization_code", "refresh_token", "password"]
  passwordConnector: local
expiry:
  idTokens: "10m"
enablePasswordDB: true
staticClients:
  - id: p05-06-kubectl
    name: kubectl
    secret: <random hex>
    redirectURIs:
      - http://localhost:8000
  - id: p05-06-other
    name: another application
    secret: <random hex>
    redirectURIs:
      - http://localhost:8000
staticPasswords:
  - email: <alice's login>
    hash: "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W"
    username: alice
    preferredUsername: alice
    userID: <a unique ID>
    groups:
      - platform-engineers
  - email: <bob's login>
    hash: "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W"
    username: bob
    preferredUsername: bob
    userID: <a unique ID>
    groups:
      - contractors
```

The `issuer` is the same URL as the one in the API server's file. Dex puts
it in its discovery document and in each token's `iss` claim, and both
appear below. The `idTokens` lifetime of 10 minutes is
the 600 seconds that step 6e reads back. The `staticClients` list holds two
clients, one for kubectl and one for another application, so 6.5 can show a
token that was issued to the wrong client. The `staticPasswords` list holds
the two users. Alice's group is `platform-engineers` and bob's is
`contractors`. The transcript's heading for step 6c says one static client,
and the config the lab ran lists two. The second is the one step 6g uses.

The Dex objects follow, complete and with the namespace at the head. The lab
created the namespace with kubectl, as the commands further down show, and
applied the other five objects from `dex.yaml`. Putting them in one block
shows the labelled namespace next to the workload it holds.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p05-06-dex
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dex
  namespace: p05-06-dex
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: dex
  namespace: p05-06-dex
spec:
  replicas: 1
  selector:
    matchLabels:
      app: dex
  template:
    metadata:
      labels:
        app: dex
    spec:
      serviceAccountName: dex
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1001
        fsGroup: 1001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: dex
          image: ghcr.io/dexidp/dex@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab # ghcr.io/dexidp/dex:v2.46.1
          command: ["/usr/local/bin/dex", "serve", "/etc/dex/config/config.yaml"]
          ports:
            - name: https
              containerPort: 5556
          readinessProbe:
            tcpSocket:
              port: https
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 20m
              memory: 64Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: config
              mountPath: /etc/dex/config
              readOnly: true
            - name: tls
              mountPath: /etc/dex/tls
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: config
          secret:
            secretName: dex-config
        - name: tls
          secret:
            secretName: dex-tls
---
apiVersion: v1
kind: Service
metadata:
  name: dex
  namespace: p05-06-dex
spec:
  clusterIP: 10.96.0.250
  selector:
    app: dex
  ports:
    - name: https
      port: 5556
      targetPort: https
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p05-06-dex
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dex-https
  namespace: p05-06-dex
spec:
  podSelector:
    matchLabels:
      app: dex
  policyTypes: [Ingress]
  ingress:
    - ports:
        - port: 5556
          protocol: TCP
```

The Deployment is the baseline, with the parts Dex adds. The root filesystem
is read-only, and the Pod has an emptyDir for `/tmp`. Its config and its
certificate come from two Secrets, mounted read-only. The ServiceAccount
token is off, and Dex ran without one. Reasoning, not measured: the lab's
Dex has memory storage and static users, so it has no reason to call the
Kubernetes API. `fsGroup` is the image's group, as the baseline asks when a
volume is mounted, and the transcript does not show whether Dex needs it.
The `default-deny` policy blocks all ingress and egress in the namespace,
and `allow-dex-https` opens ingress to port 5556 only, with no source named.
Dex worked under both policies, and the API server reached it for the keys
(step 6f). Reasoning, not measured: the transcript does not show that kindnet
enforced either policy, and the API server runs on the host network and the
port-forward goes through the kubelet, so neither path would be blocked by
them. Read this as "the lab did not need egress", not as a test of the
policies.

The lab creates the namespace, labels it, creates the two Secrets from the
Dex TLS files and the Dex config, and applies the other five objects. The
output lists each object as created.

```bash
kubectl create namespace "$DEX_NS"
kubectl label namespace "$DEX_NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n "$DEX_NS" create secret tls dex-tls --cert pki/dex.crt --key pki/dex.key
kubectl -n "$DEX_NS" create secret generic dex-config --from-file=config.yaml=pki/dex-config.yaml
kubectl apply -f dex.yaml
```

<!-- gate: output -->
```text
namespace/p05-06-dex created
namespace/p05-06-dex labeled
secret/dex-tls created
secret/dex-config created
serviceaccount/dex created
deployment.apps/dex created
service/dex created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dex-https created
```

Then the script waits for the rollout.

```bash
kubectl -n "$DEX_NS" rollout status deployment/dex --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "dex" rollout to finish: 0 of 1 updated replicas are available...
deployment "dex" successfully rolled out
```

Next the script forwards Dex's port and reads the discovery document. The
document lists the grant types, and the password grant is among them.

```bash
kubectl -n "$DEX_NS" port-forward service/dex 5556:5556 > "$work/port-forward.log" 2>&1 &
PF_PID=$!
for i in $(seq 1 30); do curl -sS --cacert "$DEX_CA" -o /dev/null https://localhost:5556/dex/.well-known/openid-configuration 2>/dev/null && break; sleep 1; done
curl -sS --cacert "$DEX_CA" https://localhost:5556/dex/.well-known/openid-configuration | jq '{issuer, token_endpoint, jwks_uri, grant_types_supported}'
```

<!-- gate: output -->
```text
{
  "issuer": "https://10.96.0.250:5556/dex",
  "token_endpoint": "https://10.96.0.250:5556/dex/token",
  "jwks_uri": "https://10.96.0.250:5556/dex/keys",
  "grant_types_supported": [
    "authorization_code",
    "password",
    "refresh_token"
  ]
}
```

**The password grant is a lab shortcut.** Dex's OAuth2 page says the grant
is deprecated and less secure. The lab uses it only because the runner has
no browser to run a browser login. The password hash is the one from Dex's
own example: its local connector page hashes the string `password`. This
is not a pattern for a real cluster. Section 6.8 describes the browser path.

#### 6.3 Anonymous requests on this cluster

With the file in place, only the three health paths stay anonymous. Every
other anonymous request gets a 401 from the authenticator, before
authorization runs. Section 3 showed the other half, on the cluster the main
lab reads: anonymous requests passed authentication and got a 403 from RBAC.
Read together, the two sections show one request answered by two layers. The
check here uses curl, because
kubectl prompts for a username on a 401, and the lab's first run hit that
prompt (the Lab header lists it).

```bash
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > pki/apiserver-ca.crt
curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w 'anonymous, namespaces: %{http_code}\n' "$SERVER/api/v1/namespaces"
curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w 'anonymous, /livez: %{http_code}\n' "$SERVER/livez"
kubectl config view --raw --minify -o json | jq 'del(.users, .contexts[0].context.user)' > "$OIDC_KC"
```

<!-- gate: output -->
```text
anonymous, namespaces: 401
anonymous, /livez: 200
```

The first line is the 401 on the namespaces list, and the second is the 200
on `/livez`, which the file keeps open. The last command in the block wrote
the kubeconfig the rest of the steps use. It keeps the cluster and deletes
the user, so the token is the only credential.

#### 6.4 An ID token, and who the API server says you are

Step 6e asks Dex for a token with the password grant. The request is a POST
to Dex's token endpoint, with the client's ID and secret, the scopes, and
the user's login and password. The `groups` scope is what puts the group
list in the token (Dex's custom scopes page).

```bash
ALICE_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$CLIENT_ID:$CLIENT_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$ALICE_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
echo "ID tokens received: $(printf '%s\n' "$ALICE_TOKEN" | grep -c '^eyJ')"
CLAIMS='split(".")[1] | gsub("-";"+") | gsub("_";"/") | . as $s | ($s + "===="[0:((4 - ($s|length) % 4) % 4)]) | @base64d | fromjson | {iss, aud, preferred_username, groups, lifetime_seconds: (.exp - .iat)}'
jq -R "$CLAIMS" <<<"$ALICE_TOKEN"
```

The token is never printed. The script counts the tokens it received and
decodes their claims, so the output shows the claims and nothing that could
be used as a token.

<!-- gate: output -->
```text
ID tokens received: 1
{
  "iss": "https://10.96.0.250:5556/dex",
  "aud": "p05-06-kubectl",
  "preferred_username": "alice",
  "groups": [
    "platform-engineers"
  ],
  "lifetime_seconds": 600
}
```

`iss` is the issuer, and `aud` is the client the token was issued to.
`preferred_username` and `groups` are the claims the file maps to the user
name and the groups. `lifetime_seconds` is `exp - iat`, the value the CEL
rule reads.

Step 6f runs `kubectl auth whoami` with the token:

```bash
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
```

<!-- gate: output -->
```text
ATTRIBUTE                                           VALUE
Username                                            oidc:alice
Groups                                              [oidc:platform-engineers system:authenticated]
```

Kubectl prints one more row, a credential ID, which changes on every run. The
block ends at the Groups row. The user is `oidc:alice`, and the groups row
lists `oidc:platform-engineers` next to `system:authenticated`.

The API server uses the `id_token` from Dex's response as the bearer token.
It does not use the `access_token` (the Kubernetes authentication page).
kubectl's `--token` takes the same value.

**A first request can fail.** A request sent right after the cluster starts
can be refused with `oidc: authenticator not initialized`. The API server
loads the identity provider's keys in the background, and the verifier polls
for them every 10 seconds (`oidc.go` in the Kubernetes source). The first run
of the script saw this message in its job log, so it was observed and not
designed. The script now polls for the first accepted request before step 6f,
out of the transcript, so the recorded output does not show whether this run
saw the message.

#### 6.5 A token for another client

Step 6g gets a second token for the same user, from Dex's second client. The
claims show `aud: p05-06-other`.

```bash
OTHER_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$OTHER_ID:$OTHER_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$ALICE_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
jq -R "$CLAIMS" <<<"$OTHER_TOKEN"
kubectl --kubeconfig "$OIDC_KC" --token "$OTHER_TOKEN" auth whoami
kubectl -n kube-system logs "kube-apiserver-$NODE" | grep 'Unable to authenticate' | grep -v 'not initialized' | tail -1 | sed 's/^.*Unable to authenticate the request" //'
```

<!-- gate: output -->
```text
{
  "iss": "https://10.96.0.250:5556/dex",
  "aud": "p05-06-other",
  "preferred_username": "alice",
  "groups": [
    "platform-engineers"
  ],
  "lifetime_seconds": 600
}
error: You must be logged in to the server (Unauthorized)
err="[invalid bearer token, oidc: verify token: oidc: expected audience \"p05-06-kubectl\" got [\"p05-06-other\"]]"
```

The API server refused the token. The file names one audience,
`p05-06-kubectl`, and this token's `aud` is `p05-06-other`, so the audience
check fails. The last line is the API server's own log entry for the refusal,
and it spells out the mismatch. Kubernetes requires at least one `audiences`
entry to match `aud` (the authentication page). One identity provider can
serve many applications, and a token issued to one of them is still refused
here.

#### 6.6 Bind the group, not the user

The identity provider sends the group `platform-engineers`. The API server
adds the `oidc:` prefix from the file, so the group is
`oidc:platform-engineers`, and the RoleBinding names that group as its
subject. The lab created its namespace with kubectl, and labelled it as in
6.2, then applied `rbac.yaml`, which it printed with `cat` first. The block
below puts the namespace and the four objects of `rbac.yaml` together. The
ConfigMap and the Secret give the checks something to read, and the Secret's
value is a lab string.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p05-06-oidc-demo
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: lab-notes
  namespace: p05-06-oidc-demo
data:
  note: readable by the platform-engineers group
---
apiVersion: v1
kind: Secret
metadata:
  name: lab-secret
  namespace: p05-06-oidc-demo
stringData:
  value: lab-only
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: configmap-reader
  namespace: p05-06-oidc-demo
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: configmap-readers
  namespace: p05-06-oidc-demo
subjects:
  - kind: Group
    name: "oidc:platform-engineers"
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: configmap-reader
  apiGroup: rbac.authorization.k8s.io
```

The Role grants `get` and `list` on configmaps and nothing else, in one
namespace. The RoleBinding's subject is a Group, with the name as the
authenticator will produce it, prefix included. Reasoning, not measured: a
binding to the bare name `platform-engineers` would match no one on this
cluster, because the authenticator never produces that name.

Step 6h checks the group binding with alice's token, then with bob's.

```bash
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" -n "$DEMO_NS" get configmaps -o name
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" -n "$DEMO_NS" get secrets
```

<!-- gate: output -->
```text
configmap/kube-root-ca.crt
configmap/lab-notes
Error from server (Forbidden): secrets is forbidden: User "oidc:alice" cannot list resource "secrets" in API group "" in the namespace "p05-06-oidc-demo"
```

Alice's token lists the two configmaps in the namespace: the one the lab made
and `kube-root-ca.crt`. The request for secrets is forbidden, because the
Role grants `get` and `list` on configmaps only.

```bash
BOB_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$CLIENT_ID:$CLIENT_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$BOB_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
kubectl --kubeconfig "$OIDC_KC" --token "$BOB_TOKEN" auth whoami
kubectl --kubeconfig "$OIDC_KC" --token "$BOB_TOKEN" -n "$DEMO_NS" get configmaps -o name
```

<!-- gate: output -->
```text
ATTRIBUTE                                           VALUE
Username                                            oidc:bob
Groups                                              [oidc:contractors system:authenticated]
Extra: authentication.kubernetes.io/credential-id   [JTI=8b6fdef8-2720-47bb-977d-ef5dec3b09f1]
Error from server (Forbidden): configmaps is forbidden: User "oidc:bob" cannot list resource "configmaps" in API group "" in the namespace "p05-06-oidc-demo"
```

Bob's token authenticates. The whoami output shows `oidc:bob` in the group
`oidc:contractors`, and this block keeps the credential ID row that 6.4 left
out. His request for configmaps is forbidden, because no
binding names that group. Authentication and authorization are separate
answers. Bob is known to the cluster and still has no access. RBAC has no
deny rules, so access comes only from a binding, and the binding names a
group, not a user.

**Reasoning, not measured.** A new engineer who joins `platform-engineers` in
the identity provider gets the binding's rights on the next token, with no
change in the cluster. Leaving the group takes effect when the last token
that carries it expires. The rule in 6.1 caps token life at 900 seconds, so
that is the most a removed group can keep working. The lab did not measure
either case.

#### 6.7 Edit the file, not the API server

Step 6i tightens the cap from 900 seconds to 300, by editing the file while
the API server runs. The token from step 6e lives 600 seconds, so the new
cap refuses it.

```bash
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
sed 's/<= 900/<= 300/' auth/authentication-config.yaml > auth/authentication-config.yaml.new
mv auth/authentication-config.yaml.new auth/authentication-config.yaml
grep 'claims.exp' auth/authentication-config.yaml
for i in $(seq 1 60); do kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami >/dev/null 2>&1 || break; sleep 5; done
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
kubectl -n kube-system logs "kube-apiserver-$NODE" | grep 'Unable to authenticate' | grep -v 'not initialized' | tail -1 | sed 's/^.*Unable to authenticate the request" //'
```

<!-- gate: output -->
```text
ATTRIBUTE                                           VALUE
Username                                            oidc:alice
Groups                                              [oidc:platform-engineers system:authenticated]
Extra: authentication.kubernetes.io/credential-id   [JTI=818da5c6-af4a-4f63-b788-cbdb20e04f41]
      - expression: 'claims.exp - claims.iat <= 300'
error: You must be logged in to the server (Unauthorized)
err="[invalid bearer token, oidc: error evaluating claim validation expression: validation expression 'claims.exp - claims.iat <= 300' failed: the ID token lives longer than this cluster allows]"
```

The first whoami runs before the edit and succeeds. The grep in the same step
shows the new limit in the file. After the edit, the same token is refused,
and the log names the rule and the message the file gave it. The script did not
restart the API server.

Kubernetes reloads the file when it changes (the authentication page). The
edit should be atomic: write a new file beside the old one, then rename it
over the old one, so the server never reads half an edit. The script does that
with `sed` and `mv`. The same page names a metric that records the last
reload. Its name is long, so it is set apart here:

```text
apiserver_authentication_config_controller_automatic_reload_last_timestamp_seconds
```

The lab did not read that metric. The transcript does not time the reload,
so this section gives no reload time.

#### 6.8 The interactive path, not run

This subsection is cited and not run. A person logs in through a browser,
and the runner has no browser, so the password grant in 6.2 stands in for
that step and for nothing else. Kubernetes has no web interface that starts
a login. The user authenticates to the identity provider first, and kubectl
then sends the token it gets (the authentication page).

kubelogin is a kubectl plugin that does the browser step. Install it with
`kubectl krew install oidc-login` or `brew install kubelogin` (its README).
Krew plugins are not audited for security ([appendix A, section
9](../appendix/A-kubectl-cheatsheet.md#9-your-own-kubectl-kuberc-plugins-krew)).
Its setup page sets up the kubeconfig user with an exec entry. An exec
credential plugin runs as you, and the kuberc policy in appendix A section 9
limits which ones may run. The entry below is a fragment. It has no `kind:`
line, because it belongs in a kubeconfig's `users` list.

```yaml
# Not run. A kubeconfig user that runs kubelogin for a browser login.
users:
  - name: oidc-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: kubectl
        args:
          - oidc-login
          - get-token
          - --oidc-issuer-url=<https issuer URL>
          - --oidc-client-id=<client ID>
          - --oidc-extra-scope=groups
          - --certificate-authority=<path to the issuer CA>
          - --token-cache-storage=keyring
        interactiveMode: Never
```

The flags do the following (kubelogin's usage page).
`--oidc-extra-scope=groups` asks the issuer for the groups claim, and Dex's
kubelogin guide sets extra scopes the same way. `--oidc-client-secret` is
needed when the provider requires a client secret (setup page).
`--certificate-authority` names the issuer's CA, the one from 6.1.
`--token-cache-storage=keyring` keeps cached tokens in the operating
system's keyring. The default is a file cache.

When kubectl runs the plugin, kubelogin starts a local server and opens the
browser at the issuer's login page. Its default `--listen-address` is
`127.0.0.1:8000,127.0.0.1:18000`, and it tries the addresses in order (usage
page). The client must list a redirect URI for the address the plugin gets:
`http://localhost:8000`, and `http://localhost:18000` for when port 8000 is
busy. The lab's Dex clients list only the first. The plugin takes the code
the issuer redirects back, exchanges it for tokens, caches the ID token and
the refresh token, and returns the ID token to kubectl.

This was not run. The runner has no browser, and the step needs a person at
one. `kubectl oidc-login setup` prints the setup steps for the same client,
and the lab did not run that either. The sources are the kubelogin v1.36.5
README, setup page and usage page, the client-go credential plugin text on
the Kubernetes authentication page, and Dex's kubelogin guide.

### 7. What the lab did not run

These are cited and labelled not run. None of them is evidence in this
chapter.

- **The flag edits.** Setting `--anonymous-auth=false`, `--profiling=false`,
  `readOnlyPort: 0`, the kubelet's anonymous and authorization settings, and
  `--client-cert-auth=true` on a node that starts without them needs a cluster
  built with those settings. A fresh kind cluster did not come up during
  this run, and the chapter does not know why. Section 6 later built one with
  `--authentication-config`, and that cluster came up. A plain cluster with no
  patches failed in the same kubeadm wait. The cluster the lab reads already
  runs the secure side, so the before-and-after kube-bench comparison, the
  re-attack after hardening, and an open read-only port are not shown here.
  The settings are cited to the
  [kube-apiserver](https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/)
  and [kubelet
  configuration](https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/)
  references.
- **A real kubeadm upgrade.** The kubeadm upgrade page says to move one minor
  version at a time, and it supports 1.36.x to 1.37.x and patch releases
  within 1.37. The page's command sequence (plan, apply, drain, upgrade the
  kubelet, uncordon) was read, not run.
- **Node OS hardening.** The securing-a-cluster page covers the cluster's own
  surfaces and links the Linux node guidance separately. It was read, not run
  on a host.
- **Verifying the node's binaries.** The lab checked the workstation's kubectl
  only.
- **The interactive login.** The browser path through kubelogin, with its
  kubeconfig `exec` entry, is described in
  [section 6.8](#68-the-interactive-path-not-run) from the kubelogin v1.36.5
  documentation, the Kubernetes authentication page and Dex's kubelogin guide.
  The runner has no browser, so the script used the password grant. Cited, not
  run.
- **The reload metric.** The authentication page names a metric that records
  the last reload of the file, and
  [section 6.7](#67-edit-the-file-not-the-api-server) gives its name. The lab
  did not read it, and it did not time the reload. Cited, not run.

## How it works under the hood

**Anonymous requests.** The API server's authenticator labels a request that
no other authenticator accepts as `system:anonymous`, in the group
`system:unauthenticated`. Anonymous access is enabled by default when the
authorization mode is anything other than `AlwaysAllow`. With `AlwaysAllow`,
it is off by default. The flag `--anonymous-auth=false` would make the
authenticator refuse anonymous requests with a 401 before RBAC is consulted,
but it also refuses the anonymous requests that the API server's own health
probes send, so those probes fail with 401. Kubernetes issue kubeadm#3174
reports that failure. The supported form is an `AuthenticationConfiguration`
with `anonymous.enabled: true` and `conditions` that name `/livez`, `/readyz`
and `/healthz`, so only the probes stay anonymous. That form cannot be combined
with the flag.

**The kubelet's two ports.** The secure port runs the authenticator on each
request, then asks the API server for a decision through the webhook. The
read-only port has no authentication. Its `readOnlyPort` setting defaults to
`0`, which turns it off.

**Authorization caching.** The kubelet caches each webhook decision for the
configured time. The defaults in its configuration reference are 5 minutes for
an allow and 30 seconds for a denial. That cache is why the lab waits before
it probes after each RBAC change.

**etcd's client port.** With `--client-cert-auth=true`, etcd completes the TLS
handshake only when the client presents a certificate signed by its trusted
CA. A client without one gets the `certificate required` alert, which the lab
saw.

**How kube-bench reads a node.** Run with `hostPID`, it lists each
control-plane process and reads its command-line flags, which is how it learns
the API server's settings. It reads the kubelet and etcd config files through
the `hostPath` mounts. The benchmark decides which checks apply. The version
map decides which benchmark that is when none is named, and the map in v0.16.0
stops at 1.34. kube-bench's `cfg` directory also carries managed-service
benchmarks such as `eks` and `gke`, which apply to a managed control plane
where the flags are not yours to set.

**Keyless signatures.** A keyless signature ties a binary to an identity and
an issuer, not to a key you hold. The certificate in the `.cert` file names
the identity that signed, and cosign checks that name against the one you
pass. Checking the identity is what makes a keyless check meaningful.

**The jwt authenticator.** The same file can take a `jwt` list next to
`anonymous`. Each entry names an issuer and its CA, the audiences a token may
carry, CEL rules over its claims, and how its claims map to a user name and
groups. The API server starts its verifier in the background, so the server
starts even when the issuer is unreachable. Until the verifier has the
issuer's keys, tokens are refused with `authenticator not initialized`. The
verifier polls for the keys every 10 seconds. The server reloads the file
when it changes, and it takes the ID token, not the access token, as the
bearer token. Setting any `--oidc-*` flag together with
`--authentication-config` is an error, and the server exits (the
authentication page). [05.01](01-authn-authz-rbac.md) cites the shape of the
`jwt` list and does not run it. Section 6 runs it.

## Production notes

- A managed control plane has no flags you can set. Read the provider's
  settings, run the managed benchmark profile, and read the provider's upgrade
  notes.
  [10.01](../10-cloud-and-managed-kubernetes/01-managed-kubernetes-model.md)
  explains what the provider runs for you.
- etcd in production is a high-availability and backup problem as well as a
  TLS one.
  [11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md)
  covers that side.
- Signed images and provenance are [05.03](03-supply-chain.md) here and
  [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md) in
  production.
- Replace the password grant with the authorization-code flow and a real
  connector. Dex's OAuth2 page calls the password grant deprecated and less
  secure. Section 6.8 describes the browser path.
- Serve the identity provider over https, with a certificate from a CA that
  has the CA flag set, and keep it reachable from the API server. Dex's guide
  says the API server must be able to reach Dex. The browser needs the same
  address for the login (reasoning).
- Keep ID tokens short. Dex's token page recommends about 10 minutes, and the
  CEL rule in section 6.1 is the cap the API server enforces.
- Prefix and review the group names. The identity provider is now on the trust
  path, so each group it can issue is a name that RBAC may bind. Reasoning,
  not measured here.

## Quick Reference

The secure forms only. Each line is a setting from the sections above.

```yaml
# AuthenticationConfiguration, passed with --authentication-config: anonymous
# requests reach only the three health endpoints the probes use
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
anonymous:
  enabled: true
  conditions:
    - path: /livez
    - path: /readyz
    - path: /healthz
```

```sh
# API server: that file, no profiling endpoint, RBAC after Node
kube-apiserver --authentication-config=/etc/kubernetes/authentication-config.yaml --profiling=false --authorization-mode=Node,RBAC
```

```yaml
# KubeletConfiguration: no read-only port, no anonymous requests, webhook authorization
readOnlyPort: 0
authentication:
  anonymous:
    enabled: false
authorization:
  mode: Webhook
```

```yaml
# etcd: a client must present a certificate, and so must a peer
- --client-cert-auth=true
- --peer-client-cert-auth=true
```

```yaml
# A monitoring token: the kubelet's stats endpoint and nothing else
rules:
  - apiGroups: [""]
    resources: ["nodes/stats"]
    verbs: ["get"]
```

```sh
# The benchmark is named, so the totals mean what they say
kube-bench run --benchmark cis-1.12
```

Section 6 adds three fragments. The first is a `jwt` list to put next to
`anonymous` in the file above. The second binds a group. The third is a
kubeconfig user, and it is not run in this lab (section 6.8).

```yaml
# Added to the AuthenticationConfiguration above, next to anonymous: one jwt
# issuer, its CA, a CEL cap of 900 seconds, and prefixed claim mappings
jwt:
  - issuer:
      url: <https issuer URL>
      audiences:
        - <client ID>
      certificateAuthority: |
        <PEM>
    claimValidationRules:
      - expression: 'claims.exp - claims.iat <= 900'
        message: the ID token lives longer than this cluster allows
    claimMappings:
      username:
        claim: preferred_username
        prefix: "oidc:"
      groups:
        claim: groups
        prefix: "oidc:"
```

```yaml
# RoleBinding subject: a group from the identity provider, with its prefix
subjects:
  - kind: Group
    name: "oidc:platform-engineers"
    apiGroup: rbac.authorization.k8s.io
```

```yaml
# Not run in this lab (section 6.8): a kubeconfig user that runs kubelogin.
# It is a fragment, so it has no kind line.
users:
  - name: oidc-user
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: kubectl
        args:
          - oidc-login
          - get-token
          - --oidc-issuer-url=<https issuer URL>
          - --oidc-client-id=<client ID>
          - --oidc-extra-scope=groups
          - --certificate-authority=<path to the issuer CA>
          - --token-cache-storage=keyring
        interactiveMode: Never
```

## Test your understanding

1. **An anonymous request to `/api/v1/pods` returns 403 on this cluster. What
   single change would turn that into a 200, and why does the 403 not already
   protect the cluster against it?**
    <details><summary>Show answer</summary>

    A ClusterRoleBinding that grants `view` to the group
    `system:unauthenticated`. The request passes the authenticator as
    `system:anonymous`, so RBAC is the only gate, and RBAC refuses it only
    because no such binding exists. One permissive binding removes the gate,
    which is why turning off anonymous access in an
    `AuthenticationConfiguration` is a second, independent control.

    </details>

2. **A kubelet grant was applied, and a probe made straight after it still
   returned 403. Why, and what does the lab's 35-second wait do?**
    <details><summary>Show answer</summary>

    The kubelet caches a denial for 30 seconds, so the probe read the old
    decision. Nothing about the RBAC object was wrong. The wait lets the cached
    denial expire before the probe runs.

    </details>

3. **kube-bench fails check `1.2.15` on this node. What is the fix, and what
   does the fix leave open?**
    <details><summary>Show answer</summary>

    Set `--profiling=false` on the API server, the controller manager and the
    scheduler. The check reads an absent flag as profiling on. The fix does not
    touch the kubelet or etcd settings, which the same benchmark checks
    separately. On this node they already pass, but a rebuilt node can fail
    them.

    </details>

4. **Why does the kube-bench Job drop every capability and then add
   `DAC_READ_SEARCH` back?**
    <details><summary>Show answer</summary>

    The Job runs as root, but reading a file whose permission bits deny the
    reader is a separate right. Dropping every capability removed that right,
    and the first run failed with `permission denied`. `DAC_READ_SEARCH` gives
    back read access to any file and directory. It also lets the Job invoke
    `open_by_handle_at(2)`, a call that container escapes have used
    (capabilities(7)), and the lab did not test that. The Job runs as root with
    `hostPID`, so the capability reaches further than the node's logs and
    configuration. A narrower form is a non-root user with group read access to
    the paths it needs. This Job keeps the capability as a recorded exception.

    </details>

5. **The `kube-bench` namespace is labelled `privileged`. What makes that
   acceptable here, and what does it still require?**
    <details><summary>Show answer</summary>

    The job needs `hostPID` and `hostPath` to read the node, which the baseline
    forbids, and the lab creates the namespace and deletes it when it finishes.
    Its exception is recorded in the exceptions registry, with its reason, this
    chapter, and an expiry date within 12 months. A `privileged` namespace with
    no entry is a finding, not a lab.

    </details>

6. **A token for the right user, with a valid signature, is refused with 401.
   Name two causes that the lab hit, and say how the API server log tells
   them apart.**
    <details><summary>Show answer</summary>

    An audience the file does not list. The log says `expected audience` and
    names the audience it got (step 6g). A CEL rule that fails. The log says
    `validation expression ... failed` and gives the rule's `message` (step
    6i). A third cause is a request sent before the verifier has the issuer's
    keys, which the log reports as `authenticator not initialized`.

    </details>

7. **Bob's token is accepted, and his request for configmaps is forbidden.
   Where is that decided, and what change would let him read them?**
    <details><summary>Show answer</summary>

    RBAC decides, after authentication has already named him. The change goes
    in the identity provider: add bob to `platform-engineers`, so the group
    binding applies. Do not add a binding for `oidc:bob`. Reasoning, not
    measured: a token issued before the change keeps its old groups until it
    expires.

    </details>

## Further reading

- Kubernetes:
  [Authenticating](https://kubernetes.io/docs/reference/access-authn-authz/authentication/),
  for the anonymous user, its group and the `--anonymous-auth` default.
- Kubernetes: [Kubelet authentication and
  authorization](https://kubernetes.io/docs/reference/access-authn-authz/kubelet-authn-authz/),
  for the fine-grained mapping, the `nodes/proxy` warning, and the feature
  state.
- Kubernetes: [Kubelet configuration
  reference](https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/),
  for the defaults of `readOnlyPort`, anonymous access, authorization and the
  webhook cache times.
- Kubernetes: [kube-apiserver
  reference](https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/),
  for the `--anonymous-auth` default.
- Kubernetes: [Securing a
  cluster](https://kubernetes.io/docs/tasks/administer-cluster/securing-a-cluster/),
  which covers the kubelet, etcd and the Linux node guidance.
- Kubernetes: [Static
  Pods](https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/),
  for the directory the kubelet scans for control-plane manifests.
- Kubernetes: [Verify signed
  artifacts](https://kubernetes.io/docs/tasks/administer-cluster/verify-signed-artifacts/),
  for the cosign identity, issuer and file names used in section 5.
- Kubernetes: [Install kubectl on
  Linux](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/), for
  the checksum file and the check command.
- Kubernetes: [Upgrading kubeadm
  clusters](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/),
  for the one-minor-version rule. Not run.
- etcd: [Security model](https://etcd.io/docs/v3.5/op-guide/security/), for
  the client certificate flags and the refusal.
- kube-bench:
  [aquasecurity/kube-bench](https://github.com/aquasecurity/kube-bench), for
  the benchmark files and the version map used in v0.16.0.
- Kubernetes: [RBAC
  authorization](https://kubernetes.io/docs/reference/access-authn-authz/rbac/),
  for group subjects and additive rules. The Authenticating page above also
  gives the `jwt` fields, the CEL claim rules, the reload rule and the
  client-go credential plugins that section 6 uses.
- Dex: [Using Kubernetes with Dex](https://dexidp.io/docs/guides/kubernetes/),
  for what the API server needs from Dex.
- Dex: [Local connector](https://dexidp.io/docs/connectors/local/), for static
  users, the bcrypt hash and the password grant.
- Dex: [OAuth2](https://dexidp.io/docs/configuration/oauth2/), for the grant
  types and the warning about the password grant.
- Dex: [config.yaml.dist at
  v2.46.1](https://github.com/dexidp/dex/blob/v2.46.1/config.yaml.dist), for
  the config fields that section 6.2 lists.
- Dex: [Kubelogin
  guide](https://dexidp.io/docs/guides/kubelogin-activedirectory/), for the
  extra scopes and the CA option in a kubelogin setup. Not run.
- kubelogin:
  [README](https://github.com/int128/kubelogin/blob/master/README.md),
  [setup](https://github.com/int128/kubelogin/blob/master/docs/setup.md) and
  [usage](https://github.com/int128/kubelogin/blob/master/docs/usage.md), for
  the flags and the exec entry (v1.36.5). Not run.
- Dex: [Tokens](https://dexidp.io/docs/configuration/tokens/), for the
  short ID token lifetime it recommends and the claims in a token.
- Dex: [Custom scopes, claims and client
  features](https://dexidp.io/docs/configuration/custom-scopes-claims-clients/),
  for the `groups` scope.
- Dex: [Dockerfile at
  v2.46.1](https://github.com/dexidp/dex/blob/v2.46.1/Dockerfile), for the
  `dex:dex` user with UID and GID 1001.
- Kubernetes source: [`oidc.go` at
  v1.37.0](https://github.com/kubernetes/kubernetes/blob/v1.37.0/staging/src/k8s.io/apiserver/plugin/pkg/authenticator/token/oidc/oidc.go),
  for the verifier that starts in the background and polls every 10 seconds.
- kind: [Configuration](https://kind.sigs.k8s.io/docs/user/configuration/),
  for `extraMounts`, `kubeadmConfigPatches` and the service subnet.

