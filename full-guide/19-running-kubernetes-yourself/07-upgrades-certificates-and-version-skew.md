# Upgrades you run: kubeadm, certificates, skew and removed APIs

> Nobody upgrades a kubeadm cluster for you. Three clocks decide when you
> must: the release cadence, one-year certificates and API removals. This
> chapter moves a cluster one minor version in the order the skew policy
> allows, and reads what each step changed.

**Estimated time:** a read, then the scripted lab. In the recorded run the
cluster was ready after 45 seconds and the one `kubeadm upgrade apply` took
201 seconds.

**Prerequisites:**

- [19.05][c1905]: the expired client certificate drill, which shows the
  lockout a lapsed certificate causes.
- [19.06][c1906]: take an etcd snapshot first. The upgrade is the step
  that needs it.
- [08.01][c0801]: the upgrade order and the deprecated-API audit, narrated.
  This chapter runs the kubeadm part of it.
- [00.04][c0004]: the control plane components and what each one reads.
- [11.08][c1108]: HA control planes and the etcd members they share.
- [00.07][c0007]: the kind cluster the lab builds.

**You'll know after this:**

- the order a minor upgrade moves the components, and the skew each step
  allows
- what `kubeadm certs check-expiration` lists, and the kubelet certificate
  it leaves out
- what `kubeadm upgrade apply` renews, and why a running component may keep
  presenting the old certificate
- how `kubeadm upgrade plan`, `diff` and `apply` divide the work, and why a
  hand edit to a static Pod manifest does not survive
- where the app waits when you drain the only worker
- how pluto and kubent find removed APIs, and which cases each one misses
- how to read a feature gate stage change in `kubernetes_feature_enabled`
- what `--upload-certs` leaves in the cluster, and the clock on it

<!-- tags: security, kubernetes, kubeadm, upgrades, certificates,
     version-skew, deprecation, pki -->

## Why this exists

On a kubeadm cluster the upgrade is yours from start to end. kubeadm does
the work on each node, but the order, the backup, the drain and the check
that the app survived all come from you. Three clocks decide when you have
to act.

The release clock. Kubernetes maintains the three newest minor versions.
On 2026-12-12 those are 1.37, 1.36 and 1.35, and each patch line gets about
one year of patch support ([version skew policy][skew]). A cluster that
stays on an unmaintained minor gets no fixes.

The certificate clock. kubeadm makes client certificates that expire after
one year ([kubeadm certificates][kubeadm-certs]). When one lapses, the
component that presents it stops working. [19.05][c1905] shows that
lockout on purpose. The upgrade renews most of these certificates, which
makes it the natural time to look at them.

The API clock. A beta API version is deprecated no more than nine months or
three minor releases after it is introduced (whichever is longer). It is no longer served nine
months or three minor releases after deprecation, whichever is longer
([deprecation policy][dep]). A manifest written against an old beta can
stop applying after the upgrade. Finding those objects before the upgrade
is part of this chapter.

[08.01][c0801] narrates the upgrade order and runs the audit that comes
before it, but it does not run `kubeadm upgrade`. A kind node carries kubeadm,
so once its binaries are swapped it upgrades like any kubeadm node. The lab in
this chapter runs `kubeadm upgrade plan`, `diff`, `apply` and `node` inside
kind nodes (steps 16 to 23).

The lab takes a v1.36.4 cluster to v1.37.4, the newest 1.37 patch on
2026-12-12. The same upgrade as an edit to objects, with Cluster API, is
chapter [19.08][c1908].

## Mental model

Ask three questions in order before you run any command. Each answer is a
file or a number you can check on the cluster.

### Which binary runs next

The order is set by the skew policy ([upgrade order][skew-order]).

1. kube-apiserver first. Every HA instance stays within one minor version
   of the others. Skipping a minor is not supported, even on a single
   control plane node.
2. kube-controller-manager, kube-scheduler and cloud-controller-manager
   next. None of them may be newer than the apiserver.
3. kubelet and kube-proxy last, one node at a time.

kubectl only has to stay within one minor version of the apiserver, in
either direction. Here are the numbers for a v1.37 apiserver:

| Component | Allowed against an apiserver at 1.37 |
|---|---|
| kube-apiserver, other HA instances | within one minor of each other |
| controller manager, scheduler, cloud controller manager | 1.36 or 1.37 |
| kubelet | 1.34 to 1.37 |
| kube-proxy | 1.34 to 1.37, within three minors of its kubelet |
| kubectl | 1.36 to 1.38 |

The skew page does not cover kubeadm. The kubeadm upgrade page does
([kubeadm upgrade][kubeadm-upgrade]). A kubeadm binary refuses a target one
minor version above itself. The v1.37.4 kubeadm in the lab refused v1.38.0
(step 16b). A kubeadm upgrade supports v1.36.x to v1.37.x, and then
v1.37.x to a later v1.37.y. Skipping a minor is not supported.

### Which files kubeadm owns

kubeadm writes three things on each node: the static Pod manifests under
`/etc/kubernetes/manifests`, the certificates under `/etc/kubernetes/pki`, and
the kubelet configuration. An upgrade rewrites the manifests from the
kubeadm-config ConfigMap, so a change that must last belongs in that
ConfigMap.

A hand edit to a manifest does not survive. The lab added a flag by hand to
`kube-apiserver.yaml`. `kubeadm upgrade diff` showed the flag as a removal,
and `kubeadm upgrade apply` removed it (steps 17b, 17c and 18b). The same
rule holds for the `runtimeConfig` key. It lives in the ConfigMap as an
apiServer extra argument, and removing it there is what removes
`--runtime-config` from the regenerated manifest (steps 17 and 17c).

### Which API versions the new server still serves

A beta API that is new since Kubernetes 1.24 is off by default
([KEP-3136][kep-3136]). It is on when `--runtime-config` turns it on ([API
versioning][api-ver]). The lab turned on `networking.k8s.io/v1beta1` and
`storage.k8s.io/v1beta1`, and a `kubectl get` on a ServiceCIDR printed a
deprecation warning. After the upgrade both groups were gone from
`kubectl api-versions`, and the same `get` returned "the server doesn't
have a resource type" (steps 13 and 18b). The removal is in the 1.37
source, and the upstream migration guide does not list it yet
([deprecation guide][dep-guide]). The tools disagree on it. pluto marks
the lab's VolumeAttributesClass `v1beta1` as deprecated and not removed at
1.37, and kubent 0.7.3 has no rule for it (steps 3 and 4).

## Threats and controls

An upgrade can leave a cluster in a worse state than it started. The rows
below are the ways that happens here.

| Threat | Control | Deeper |
|---|---|---|
| A kubeadm certificate expires | Check expiry, renew, upgrade within a year | Steps 11, 12 and 19; [19.05][c1905] |
| The CA private keys sit in a Secret after a join | Delete the `kubeadm-certs` Secret when the joins finish | Step 25; [11.08][c1108] |
| A copied `admin.conf` or `super-admin.conf` | Per-user kubeconfigs from `kubeadm kubeconfig user` | Step 12b; [kubeconfig users][kc-user] |
| A truncated or swapped binary | Check the SHA-256 against a pin you hold, and verify the release signature as in [08.01][c0801] step 6 | Steps 1 and 14; [05.06][c0506] |
| A kubelet outside the skew window | Read the skew table before each node | Step 8; [skew policy][skew] |
| A removed API breaks a manifest or a client | Scan files, and read the apiserver metric | Steps 2 to 5, 13 and 18b |
| A hand edit to a static Pod manifest is lost | Run `kubeadm upgrade diff` first | Step 17c |
| A preflight failure ignored by habit | Pass `--ignore-preflight-errors` only for a failure you have read | Step 16b |

Three of those rows need a note.

The join key gives access to cluster sensitive data. `--upload-certs` puts
the shared control plane certificates, with the CA private keys, into a Secret
encrypted with that key. The Secret and the key both expire after two hours
([HA join][ha-kubeadm]), and step 25 reads what the Secret holds. Treat the
key and the Secret as credentials.

`super-admin.conf` is issued to `system:masters`, which bypasses RBAC.
`admin.conf` is bound to `cluster-admin`. Give named people and tools their
own kubeconfig with `kubeadm kubeconfig user` ([kubeconfig users][kc-user]).

On kind the kubeadm preflight fails on the node's kernel config, so the lab
runs `apply` and `node` with `--ignore-preflight-errors=SystemVerification`.
The flag belongs to kind only. On a real node it can hide a kernel or cgroup
problem, so read the failure first (steps 16b and 18).

## Diagrams

### Diagram A: the order of a minor upgrade

```mermaid
flowchart TD
    A["1. etcd snapshot (19.06)"] --> B["2. Swap in the new kubeadm, check its SHA-256"]
    B --> C["3. kubeadm upgrade plan, then diff"]
    C --> D["4. kubeadm upgrade apply v1.37.4 on the first control plane node"]
    D --> E["5. kubeadm upgrade node on each other control plane node"]
    E --> F["6. Per node: kubeadm upgrade node (workers), drain"]
    F --> G["7. Swap the kubelet binary, restart the kubelet"]
    G --> H["8. Uncordon, then the next node"]
```

The chart shows order, not measured times. Between steps 4 and the end of the
node loop, the control plane is at v1.37.4 and the kubelets are still at
v1.36.4. The lab held that state on purpose (step 21). A kubelet may trail the
apiserver by up to three minors, so the cluster is legal in it.

### Diagram B: which certificates move, and what moves them

```text
/etc/kubernetes/pki
  ca, etcd-ca, front-proxy-ca     not rotated by kubeadm out of the box
  apiserver                       renewed by kubeadm upgrade
  apiserver-kubelet-client        renewed by kubeadm upgrade
  apiserver-etcd-client           renewed by kubeadm upgrade
  front-proxy-client              renewed by kubeadm upgrade
  etcd-server, etcd-peer,
  etcd-healthcheck-client         renewed by kubeadm upgrade
/etc/kubernetes
  admin.conf                      renewed by kubeadm upgrade
  super-admin.conf                renewed by kubeadm upgrade
  controller-manager.conf         renewed by kubeadm upgrade
  scheduler.conf                  renewed by kubeadm upgrade
/var/lib/kubelet/pki
  kubelet client pair             rotated by the kubelet, not by kubeadm
  sa.key, sa.pub                  no expiry, not rotated
external CA (if you use one)      not managed by kubeadm
```

A joining control plane node receives the shared CAs and `sa.key` and
`sa.pub` from the `kubeadm-certs` Secret (step 25) and generates its own leaf
certificates. With stacked etcd, kubeadm runs etcd on each control plane node
and handles its certificates. With external etcd, you supply `etcd-ca` and the
`apiserver-etcd-client` certificate, and kubeadm does not renew them:
`check-expiration` marks them EXTERNALLY MANAGED.

Two rows need care. The kubelet's client pair is not in the upgrade's renewed
list, and the kubelet rotates it itself (step 19). kubeadm cannot manage a
certificate that an external CA signed, so those are yours to renew. Its
documentation also says kubeadm does not support rotating or replacing the CA
certificates out of the box ([certificate authority
rotation][kubeadm-certs-ca]).

The lab listed the renewed serials after `apply` (step 19). The apiserver and
etcd presented renewed certificates on the wire with no restart, which it
checked with `openssl s_client` against the file (step 12, and again for etcd
in step 19). The kubeadm page warns that dynamic certificate reload is not
supported for every component, and the lab did not test the controller manager
or the scheduler ([certificates][kubeadm-certs-auto]). Restart those Pods
after a manual renewal unless you can confirm the new serial.

## Hands-on: a one-minor kubeadm upgrade on kind

**Run it with its script.** The blocks below show what
[labs/19-07.sh](../examples/security-lab/labs/19-07.sh) runs, so do not paste
them as they stand.

This section runs the upgrade on a kind cluster of one control plane node and
one worker. Both start at v1.36.4, and the control plane moves to v1.37.4.
Run it only against clusters you own: the script builds its own kind cluster
and deletes it at the end, and it touches no other cluster. Every command is
copied from the lab's recorded run, and every output block is copied line for
line from the same run.

### Lab header

- **Tier.** A, kind. The harness recorded the run on a GitHub-hosted runner
  with 4 vCPU and 16 GiB of memory, Ubuntu 26.04, at [the run][lab-run]. The
  transcript header says "a kind cluster of 0 nodes". That count does not
  describe this run: [the script][lab-script] makes its own cluster, and the
  harness made none. The run was not made on the lab host.
- **Run it.** From the repository root: `bash
  full-guide/examples/security-lab/labs/19-07.sh`. The host needs a local
  Docker engine, curl, openssl, jq and about 1 GiB of free memory (the peak
  measured below was 731 MiB). The script checks for docker, openssl, curl
  and jq and exits with a message if one is missing.
- **Files.** [labs/19-07.sh][lab-script] runs the lab.
  [evidence/19-07.txt][lab-evidence] is the transcript. The script refuses a
  remote Docker engine, because it works on the node containers with `docker
  exec` and `docker cp`.
- **Versions.** kind v0.33.0 ([release][kind-release]); kindest/node v1.36.4,
  pinned by this digest:
  `sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed`;
  kubectl and kubectl-convert v1.37.2; kubeadm and kubelet v1.37.4, the newest
  1.37 patch on 2026-12-12 ([stable-1.37.txt][stable-txt]); pluto 5.24.7;
  kubent 0.7.3; containerd 2.3.4 in the node, the runtime [08.01][c0801]
  names. The recording is linux/amd64 only.
- **Memory.** The two node containers peaked at 731 MiB over 29 samples, on a
  16 GiB runner. A first estimate of about 2 GiB was too high.
- **etcd.** etcd runs with `unsafe-no-fsync` here, in this disposable cluster
  and nowhere else. The setting lets etcd acknowledge writes before they reach
  disk. The script deletes the cluster when it ends.
- **Step numbers.** The transcript headings read `## step N`. The headings
  below carry the same numbers, so a claim here can be found there. A heading
  such as "Steps 6 and 7" covers two transcript steps, and a "b" step is a
  second part of the same step. The lab steps that fail on purpose are
  labelled deliberate.
- **Shell variables and helpers.** The commands use names the script sets:
  `$CP` and `$WK` are the control plane and worker node containers
  (`p19-07-upgrade-control-plane` and `p19-07-upgrade-worker`), `$NS` is the
  namespace `p19-07-app`, `$ETCD` is the etcd Pod, `$work` is the script's
  temporary directory, and `$KUBECONFIG` is the cluster's own kubeconfig file.
  `put_bin NODE NAME` copies a binary into a node with `docker cp` and renames
  it over the old one. `cert_table`, `served_serial`, `etcd_served`,
  `conf_pem` and `gate_list` are small `openssl` and `kubectl` wrappers in the
  script. Where a helper matters to what you read, the step says what it does.

**What did not work the first time.**

1. `kubeadm upgrade apply` stopped at the SystemVerification preflight on
   kind. The first script carried on and swapped the kubelets anyway. It now
   stops at a failed apply. Apply and node run with
   `--ignore-preflight-errors=SystemVerification`.
2. The v1.38.0 dry run printed the whole ConfigMap before the skew error. The
   step now filters that output.
3. The draft restarted the apiserver and etcd after renewal. Both already
   presented the new certificate, so the restarts were dropped.
4. A download of kubectl-convert for darwin/arm64 was truncated, at 35,266,560
   bytes instead of 60,869,506. Only the published SHA-256 caught it.

### Step 1: Tools at pinned releases, checked against published SHA-256

The script checks each download against a pinned SHA-256, and against the
checksum the project publishes where there is one. Four of the five tools
publish one that matches the pin. kubent publishes none, so its pin is the
guide's own, computed from the release binary. Linux/amd64 pins:

- kind v0.33.0, from the published `.sha256sum`:
  `aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d`
- kubectl v1.37.2, from [its `.sha256`][kctl-sha]:
  `c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4`
- kubectl-convert v1.37.2, from [its `.sha256`][kconv-sha]:
  `f4aa33d6dac624ce79979c9ab085bb9c07173455ba0c2b1e15d9330b141f36a9`
- pluto 5.24.7, from [the release checksums][pluto-rel]:
  `32893d46f2af9de39c124e09be8ab64bfbe36479c672fd4528b304907e7df7cb`
- kubent 0.7.3, the guide's own pin, computed from [the release][kubent-rel]:
  `ac96ace138f18a864a6b5bd64643cecbab2887f868da35853812cfdecd307b6d`

The script prints one line per tool:

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
kubectl-convert v1.37.2: sha256 f4aa33d6dac624ce... matches the pin and the published file
pluto 5.24.7: sha256 32893d46f2af9de3... matches the pin and the published file
kubent 0.7.3: sha256 ac96ace138f18a86... matches the pin (the project publishes no checksum, so the pin is ours)
```

Then the versions it installed:

```bash
kind version; kubectl version --client | head -1; kubectl-convert --help | head -1; pluto version; kubent --version 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | cut -c8-
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
Convert config files between different API versions. Both YAML and JSON formats are accepted.
Version:5.24.7 Commit:34b8b64abd66f0360a16b66c6101e03e1e648910
INF version 0.7.3 (git sha 57480c07b3f91238f12a35d0ec88d9368aae99aa)
```

### Steps 2 to 5: Removed APIs in files: pluto, kubent and kubectl-convert

This part reads files and never touches a cluster. The five files in `legacy/`
are inert: nothing applies them. The script writes them, and each holds a
small object of the kind in the table.

| File | Kind | apiVersion |
|---|---|---|
| `legacy/cronjob.yaml` | CronJob | `batch/v1beta1` |
| `legacy/hpa.yaml` | HorizontalPodAutoscaler | `autoscaling/v2beta2` |
| `legacy/flowschema.yaml` | FlowSchema | `flowcontrol.apiserver.k8s.io/v1beta3` |
| `legacy/vac.yaml` | VolumeAttributesClass | `storage.k8s.io/v1beta1` |
| `legacy/current.yaml` | HorizontalPodAutoscaler | `autoscaling/v2` |

```bash
grep -H '^apiVersion' legacy/*.yaml
```

<!-- gate: output -->
```text
legacy/cronjob.yaml:apiVersion: batch/v1beta1
legacy/current.yaml:apiVersion: autoscaling/v2
legacy/flowschema.yaml:apiVersion: flowcontrol.apiserver.k8s.io/v1beta3
legacy/hpa.yaml:apiVersion: autoscaling/v2beta2
legacy/vac.yaml:apiVersion: storage.k8s.io/v1beta1
```

[Pluto][pluto] runs first, aimed at v1.37.0, the minor the upgrade lands on:

```bash
pluto detect-files -d legacy --target-versions k8s=v1.37.0 -o wide; echo "exit=$?"
```

<!-- gate: output -->
```text
NAME            NAMESPACE       KIND                      VERSION                                REPLACEMENT                       DEPRECATED   DEPRECATED IN   REMOVED   REMOVED IN   REPL AVAIL   REPL AVAIL IN  
nightly         p19-07-legacy   CronJob                   batch/v1beta1                          batch/v1                          true         v1.21.0         true      v1.25.0      true         v1.21.0        
batch-tenants   <UNKNOWN>       FlowSchema                flowcontrol.apiserver.k8s.io/v1beta3   flowcontrol.apiserver.k8s.io/v1   true         v1.24.0         true      v1.32.0      false                       
web             p19-07-legacy   HorizontalPodAutoscaler   autoscaling/v2beta2                    autoscaling/v2                    true         v1.23.0         true      v1.26.0      false                       
gold            <UNKNOWN>       VolumeAttributesClass     storage.k8s.io/v1beta1                 storage.k8s.io/v1                 true         v1.34.0         false                  true         v1.34.0        

exit=4
```

Pluto exits 4, not 3, although it found removed APIs. Exit 4 means a
replacement is unavailable in the target version, and it outranks 3. The
HPA and FlowSchema rows show `false` under REPL AVAIL, which is what sets it.
That `false` is a gap in pluto's data (no `REPL AVAIL IN`), not a missing
replacement: the REPLACEMENT column names `autoscaling/v2` and
`flowcontrol.apiserver.k8s.io/v1`, and both exist. Pluto raises exit 4
anyway, so read the rows, not just the code. The v5.24.7
[`GetReturnCode`][pluto-exit] counts a row's removal, deprecation
and missing replacement separately, then lets the highest code win. In a
pipeline, read the rows and do not treat exit 3 as the only failing code.

kubent reads the same folder. It reports the three removed objects it knows
and has no rule for the VolumeAttributesClass. Its rulesets stop at 1.32, plus
one called future. Its log goes to stderr, so the command drops it:

```bash
kubent -f legacy/cronjob.yaml -f legacy/hpa.yaml -f legacy/flowschema.yaml -f legacy/vac.yaml -f legacy/current.yaml --helm3=false -c=false -t 1.37 2>/dev/null; echo "exit=$?"
```

<!-- gate: output -->
```text
__________________________________________________________________________________________
>>> Deprecated APIs removed in 1.25 <<<
------------------------------------------------------------------------------------------
KIND      NAMESPACE       NAME      API_VERSION     REPLACE_WITH (SINCE)
CronJob   p19-07-legacy   nightly   batch/v1beta1   batch/v1 (1.21.0)
__________________________________________________________________________________________
>>> Deprecated APIs removed in 1.26 <<<
------------------------------------------------------------------------------------------
KIND                      NAMESPACE       NAME      API_VERSION           REPLACE_WITH (SINCE)
HorizontalPodAutoscaler   p19-07-legacy   web       autoscaling/v2beta2   autoscaling/v2 (1.23.0)
__________________________________________________________________________________________
>>> Deprecated APIs removed in 1.32 <<<
------------------------------------------------------------------------------------------
KIND         NAMESPACE     NAME            API_VERSION                            REPLACE_WITH (SINCE)
FlowSchema   <undefined>   batch-tenants   flowcontrol.apiserver.k8s.io/v1beta3   flowcontrol.apiserver.k8s.io/v1 (1.32.0)
exit=0
```

Note the `exit=0` after three removed APIs. kubent exits 0 even when it finds
removed resources, unless you pass `-e` (`--exit-error`), per the
[kubent README][kubent-gh]. This lab did not run that flag. A pipeline that
runs plain `kubent -f` is a gate that never fails, so add `-e` when the exit
code has to stop the build.

kubectl-convert rewrites what its scheme still knows. The CronJob becomes
`batch/v1`, and the FlowSchema becomes `flowcontrol.apiserver.k8s.io/v1`.
`head -n 4` keeps the top of each converted file:

```bash
kubectl-convert -f legacy/cronjob.yaml --output-version batch/v1 | head -n 4
```

<!-- gate: output -->
```text
apiVersion: batch/v1
kind: CronJob
metadata:
  name: nightly
```

```bash
kubectl-convert -f legacy/flowschema.yaml --output-version flowcontrol.apiserver.k8s.io/v1 | head -n 4
```

<!-- gate: output -->
```text
apiVersion: flowcontrol.apiserver.k8s.io/v1
kind: FlowSchema
metadata:
  name: batch-tenants
```

| Object | pluto 5.24.7 | kubent 0.7.3 | kubectl-convert v1.37.2 |
|---|---|---|---|
| CronJob, batch/v1beta1 | removed in 1.25 | found, removed in 1.25 | converts to batch/v1 |
| HPA, autoscaling/v2beta2 | removed in 1.26 | found, removed in 1.26 | refuses, see step 5b |
| FlowSchema, flowcontrol v1beta3 | removed in 1.32 | found, removed in 1.32 | converts to v1 |
| VolumeAttributesClass, storage v1beta1 | deprecated in 1.34, not removed at 1.37 | no rule | not run |
| HPA, autoscaling/v2 (current) | not listed | not listed | not run |

No tool is complete. Pluto says the VolumeAttributesClass is not removed at
1.37. The v1.37.4 source lists it as removed at 1.37, and the lab's metric
shows `removed_release="1.37"` for it (step 13). A file scan cannot see what a
live apiserver serves. Step 13 reads the apiserver metric
`apiserver_requested_deprecated_apis` instead, which counts what clients have
actually sent. The server-side dry-run audit and the pluto and kubent
commands are in [08.01][c0801] and are not repeated here. The upstream
[deprecation guide][dep-guide] lists removals up to v1.32 only, as fetched on
2026-12-12.

### Step 5b: Deliberate: what kubectl-convert no longer knows

This step fails on purpose. kubectl-convert cannot decode
`autoscaling/v2beta2`:

```bash
kubectl-convert -f legacy/hpa.yaml --output-version autoscaling/v2
```

<!-- gate: output -->
```text
error: unable to decode "legacy/hpa.yaml": no kind "HorizontalPodAutoscaler" is registered for version "autoscaling/v2beta2" in scheme "pkg/api/legacyscheme/scheme.go:30"
```

`autoscaling/v2beta2` is not registered in kubectl-convert's scheme, so the tool
writes nothing. Rewrite the object by hand against the `autoscaling/v2`
fields, then check it with pluto.

### Steps 6 and 7: A kind cluster at v1.36.4, and the versions in it

The script writes a kind config of one control plane node and one worker. It
turns on two beta API versions with `runtimeConfig`: `networking.k8s.io/v1beta1`
and `storage.k8s.io/v1beta1`. Both are deprecated in 1.34 and no longer served
from 1.37, so the lab can show them before the upgrade and gone after it
(steps 13 and 18b). The same config patches kubeadm to point the apiserver at
a PodSecurity admission file, the kind of file [00.07][c0007] sets up, and sets
etcd's `unsafe-no-fsync`. The config's text is in [the script][lab-script].
The cluster was ready 45 seconds after the create command started.

```bash
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 240s 2>&1 | grep -E 'Creating cluster|Set kubectl context'
```

<!-- gate: output -->
```text
Creating cluster "p19-07-upgrade" ...
Set kubectl context to "kind-p19-07-upgrade"
```

```bash
kubectl version
```

<!-- gate: output -->
```text
Client Version: v1.37.2
Kustomize Version: v5.8.1
Server Version: v1.36.4
```

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
```

<!-- gate: output -->
```text
NAME                           KUBELET   RUNTIME              OS
p19-07-upgrade-control-plane   v1.36.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
p19-07-upgrade-worker          v1.36.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
```

The node image runs Debian 13 and containerd 2.3.4. The lab reads the node
binaries with `docker exec`. `$CP` is the control plane node container:

```bash
docker exec "$CP" kubeadm version -o short
```

<!-- gate: output -->
```text
v1.36.4
```

```bash
docker exec "$CP" kubelet --version
```

<!-- gate: output -->
```text
Kubernetes v1.36.4
```

```bash
docker exec "$CP" containerd --version
```

<!-- gate: output -->
```text
containerd github.com/containerd/containerd/v2 v2.3.4 db8809540e1a7a9da5d518876894933ff55692ab
```

```bash
kubectl -n kube-system get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
```

<!-- gate: output -->
```text
NAME                                                   IMAGE
coredns-589f44dc88-7lx8g                               registry.k8s.io/coredns/coredns:v1.14.2
coredns-589f44dc88-fscc4                               registry.k8s.io/coredns/coredns:v1.14.2
etcd-p19-07-upgrade-control-plane                      registry.k8s.io/etcd:3.6.8-0
kindnet-slsn5                                          docker.io/kindest/kindnetd:v20260820-69b56db7
kindnet-tjmpr                                          docker.io/kindest/kindnetd:v20260820-69b56db7
kube-apiserver-p19-07-upgrade-control-plane            registry.k8s.io/kube-apiserver:v1.36.4
kube-controller-manager-p19-07-upgrade-control-plane   registry.k8s.io/kube-controller-manager:v1.36.4
kube-proxy-975hb                                       registry.k8s.io/kube-proxy:v1.36.4
kube-proxy-gczjs                                       registry.k8s.io/kube-proxy:v1.36.4
kube-scheduler-p19-07-upgrade-control-plane            registry.k8s.io/kube-scheduler:v1.36.4
```

etcd runs 3.6.8-0. The kubeadm v1.37.4 default is etcd 3.7.0-0
([constants.go][kubeadm-constants]), so the upgrade moves etcd too. Steps 15
and 24 print the new image.

### Step 8: The skew policy applied to those numbers

The [skew policy][skew] sets how far each component may run from the
apiserver. The script reads the apiserver and kubectl minors from
`kubectl version -o json`, the kubelet minor from the worker node, and the
kubeadm minor from the node, then prints the differences:

<!-- gate: output -->
```text
kube-apiserver minor 36, kubectl minor 37, kubelet minor 36, kubeadm minor 36
kubectl may differ from the API server by one minor: difference is 1
a kubelet may be up to three minors older than the API server and never newer: difference is 0
```

kubectl may differ by one minor and the kubelet may be up to three older, so
both differences pass. The table gives the allowed minors once the control
plane is at 1.37, from the [skew policy][skew] and the
[kubeadm upgrade page][kubeadm-upgrade]:

| Component | Relation to the apiserver at 1.37 | Allowed minors |
|---|---|---|
| kubelet | not newer, up to three older (two below 1.25) | 1.37, 1.36, 1.35, 1.34 |
| kube-proxy | not newer, up to three older | 1.37, 1.36, 1.35, 1.34 |
| controller manager, scheduler, cloud controller manager | not newer, one older | 1.37, 1.36 |
| kubectl | one minor older or newer | 1.38, 1.37, 1.36 |
| kubeadm | the skew page does not cover it | v1.36.x to v1.37.x |

After the control plane moves to v1.37.4, the kubelets sit one minor behind it,
which the kubelet row allows. kubeadm also refuses a target one minor above
itself. Step 16b shows that refusal for v1.38.0: kubeadm reports the target
as at least one minor higher than its own (38 > 37) and says the upgrade is
not supported.

A kubectl two minors behind the server is outside the one-minor window, per the
skew policy. This lab did not run it.

### Step 9: A workload to disturb

Step 9 applies one workload into a namespace that enforces `restricted`, so
the upgrade has something to disturb. The manifest is the one the script
writes to `workload.yaml`, and it carries the [baseline][c0101-baseline] in
full: [01.01][c0101] explains each field and [05.02][c0502] builds on them. The
Deployment has one replica on purpose. With one worker, the app has nowhere to
run while that worker drains, and step 23b shows that cost.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p19-07-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: p19-07-app
  namespace: p19-07-app
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p19-07-app
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p19-07-app
spec:
  replicas: 1
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      serviceAccountName: p19-07-app
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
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
              memory: 8Mi
            limits:
              memory: 16Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

`runAsUser: 65534` is the `nobody` UID, a non-zero number because
`runAsNonRoot` needs one. The `command` keeps the container running and is not
a service. The namespace labels make the API server enforce `restricted` on
every Pod in it. The ServiceAccount stops token mounting, and the default-deny
policy stops traffic nobody allowed. The read-only root filesystem and the
`/tmp` mount limit writes, and the image is pinned by digest with its tag in a
comment. The requests and the memory limit follow [01.03][c0103]. [19.04][c1904]
covers draining, and the PodDisruptionBudget step in [08.01][c0801] covers the
budget.

```bash
kubectl apply -f workload.yaml
```

<!-- gate: output -->
```text
namespace/p19-07-app created
serviceaccount/p19-07-app created
networkpolicy.networking.k8s.io/default-deny created
deployment.apps/web created
```

```bash
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase
```

<!-- gate: output -->
```text
NAME                  NODE                    PHASE
web-9797ff4bb-drfv5   p19-07-upgrade-worker   Running
```


### Step 10: An etcd snapshot before the first change

kubeadm writes its own backups under `/etc/kubernetes/tmp` on the node during
an upgrade. They stay until you clear them by hand, and they sit on the same
node as the etcd data they protect. Take an etcd snapshot yourself before the
first change, and keep a copy off the node. The [upgrade
page][kubeadm-upgrade] describes what kubeadm backs up.

The snapshot runs inside the etcd Pod, `$ETCD`, through `kubectl exec`. The
etcd image carries `etcdctl` and `etcdutl`, and the file lands in
`/var/lib/etcd`, which is a `hostPath` on the node:

```bash
kubectl -n kube-system exec "$ETCD" -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key snapshot save /var/lib/etcd/pre-upgrade.db 2>&1 | tail -n 2
```

<!-- gate: output -->
```text
Snapshot saved at /var/lib/etcd/pre-upgrade.db
Server version 3.6.0
```

`etcdutl` reads the file itself, so the status check needs no cluster:

```bash
kubectl -n kube-system exec "$ETCD" -- etcdutl snapshot status /var/lib/etcd/pre-upgrade.db -w table
```

<!-- gate: output -->
```text
+----------+----------+------------+------------+---------+
|   HASH   | REVISION | TOTAL KEYS | TOTAL SIZE | VERSION |
+----------+----------+------------+------------+---------+
| 718b1fc8 |      599 |        402 |     1.4 MB |   3.6.0 |
+----------+----------+------------+------------+---------+
```

The lab's snapshot holds 402 keys at revision 599. Your numbers will differ.

Copy the snapshot off the node. The command prints the size of the local copy:

```bash
docker cp "$CP:/var/lib/etcd/pre-upgrade.db" "$work/pre-upgrade.db" && ls -l "$work/pre-upgrade.db" | awk '{print "copied off the node:", $5, "bytes"}'
```

<!-- gate: output -->
```text
copied off the node: 1396768 bytes
```

The restore procedure and the recovery kit are in [19.06][c1906]. Read that
chapter before you need the snapshot. The lab never restores this file.

### Step 11: The certificates kubeadm made

`kubeadm certs check-expiration` lists every certificate kubeadm manages and
when it expires. Run it before any renewal, so you have a baseline:

```bash
docker exec "$CP" kubeadm certs check-expiration
```

<!-- gate: output -->
```text
[check-expiration] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[check-expiration] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.

CERTIFICATE                EXPIRES                  RESIDUAL TIME   CERTIFICATE AUTHORITY   EXTERNALLY MANAGED
admin.conf                 Dec 12, 2027 08:25 UTC   364d            ca                      no      
apiserver                  Dec 12, 2027 08:25 UTC   364d            ca                      no      
apiserver-etcd-client      Dec 12, 2027 08:25 UTC   364d            etcd-ca                 no      
apiserver-kubelet-client   Dec 12, 2027 08:25 UTC   364d            ca                      no      
controller-manager.conf    Dec 12, 2027 08:25 UTC   364d            ca                      no      
etcd-healthcheck-client    Dec 12, 2027 08:25 UTC   364d            etcd-ca                 no      
etcd-peer                  Dec 12, 2027 08:25 UTC   364d            etcd-ca                 no      
etcd-server                Dec 12, 2027 08:25 UTC   364d            etcd-ca                 no      
front-proxy-client         Dec 12, 2027 08:25 UTC   364d            front-proxy-ca          no      
scheduler.conf             Dec 12, 2027 08:25 UTC   364d            ca                      no      
super-admin.conf           Dec 12, 2027 08:25 UTC   364d            ca                      no      

CERTIFICATE AUTHORITY   EXPIRES                  RESIDUAL TIME   EXTERNALLY MANAGED
ca                      Dec 09, 2036 08:25 UTC   9y              no      
etcd-ca                 Dec 09, 2036 08:25 UTC   9y              no      
front-proxy-ca          Dec 09, 2036 08:25 UTC   9y              no      
```

The leaf certificates show `364d`, the one-year default. The three certificate
authorities show `9y`, the ten-year default. Those come from
`certificateValidityPeriod: 8760h` and `caCertificateValidityPeriod: 87600h`
in the ClusterConfiguration, as the [check-expiration
section][kubeadm-certs-check] explains.

The leaf list has eleven entries, from admin.conf to scheduler.conf.
kubelet.conf is not one of them. The kubelet rotates its own client pair under
`/var/lib/kubelet/pki`, and kubelet.conf points at the current file:

```bash
docker exec "$CP" grep client-certificate /etc/kubernetes/kubelet.conf
```

<!-- gate: output -->
```text
    client-certificate: /var/lib/kubelet/pki/kubelet-client-current.pem
```

Two kinds of certificate are outside this table. The kubelet serving
certificate is self-signed by default. A signed one needs `serverTLSBootstrap`
and CSR approval ([kubeadm certificates][kubeadm-certs],
[rotation page][cert-rotation]), and the lab did not run that. kubeadm also
cannot manage certificates signed by an external CA. For what an expired
certificate does to a cluster, see [19.05][c1905].

### Step 12: Renew by hand, and what the running components present

Renew three certificates by hand: apiserver, admin.conf and etcd-server.
kubeadm takes the names and SANs from the existing certificate, not from the
kubeadm-config ConfigMap, as the [manual renewal section][kubeadm-certs-manual]
explains. First, the baseline. The script's `cert_table` helper prints the
serial and expiry of each certificate on the control plane node, with the
serial cut to its last eight hex digits:

```bash
cert_table
```

<!-- gate: output -->
```text
apiserver                  serial=...06BBB8F4 notAfter=Dec 12 08:25:16 2027 GMT 
apiserver-kubelet-client   serial=...608A2C60 notAfter=Dec 12 08:25:16 2027 GMT 
etcd/server                serial=...4843F6A9 notAfter=Dec 12 08:25:16 2027 GMT 
front-proxy-client         serial=...1E68ADD8 notAfter=Dec 12 08:25:16 2027 GMT 
admin.conf                 serial=...698D5120 notAfter=Dec 12 08:25:16 2027 GMT 
super-admin.conf           serial=...68793230 notAfter=Dec 12 08:25:16 2027 GMT 
controller-manager.conf    serial=...9F94C219 notAfter=Dec 12 08:25:16 2027 GMT 
scheduler.conf             serial=...0DA26773 notAfter=Dec 12 08:25:16 2027 GMT 
kubelet client (rotates)   serial=...9FE3E554 notAfter=Dec 12 08:25:16 2027 GMT 
```

Now renew the three:

```bash
docker exec "$CP" kubeadm certs renew apiserver
docker exec "$CP" kubeadm certs renew admin.conf
docker exec "$CP" kubeadm certs renew etcd-server
```

<!-- gate: output -->
```text
certificate for serving the Kubernetes API renewed
# ...
certificate embedded in the kubeconfig file for the admin to use and for kubeadm itself renewed
# ...
certificate for serving etcd renewed
```

Then the same table again. Only three serials change. The apiserver serial
moves from `...06BBB8F4` to `...9CE8CEA8`, etcd/server from `...4843F6A9` to
`...9861F7E3`, and admin.conf from `...698D5120` to `...19C7EE4D`. Every other
row keeps its serial. A renewal restarts the one-year clock from the moment of
renewal: the three new expiries read 08:25:45, 29 seconds after the rest.

```bash
cert_table
```

<!-- gate: output -->
```text
apiserver                  serial=...9CE8CEA8 notAfter=Dec 12 08:25:45 2027 GMT 
apiserver-kubelet-client   serial=...608A2C60 notAfter=Dec 12 08:25:16 2027 GMT 
etcd/server                serial=...9861F7E3 notAfter=Dec 12 08:25:45 2027 GMT 
front-proxy-client         serial=...1E68ADD8 notAfter=Dec 12 08:25:16 2027 GMT 
admin.conf                 serial=...19C7EE4D notAfter=Dec 12 08:25:45 2027 GMT 
super-admin.conf           serial=...68793230 notAfter=Dec 12 08:25:16 2027 GMT 
controller-manager.conf    serial=...9F94C219 notAfter=Dec 12 08:25:16 2027 GMT 
scheduler.conf             serial=...0DA26773 notAfter=Dec 12 08:25:16 2027 GMT 
kubelet client (rotates)   serial=...9FE3E554 notAfter=Dec 12 08:25:16 2027 GMT 
```

The next two commands print the serial each server presents on the wire:

```bash
echo "the API server presents: $(served_serial)"
echo "etcd presents:           $(etcd_served)"
```

<!-- gate: output -->
```text
the API server presents: serial=...9CE8CEA8
# ...
etcd presents:           serial=...9861F7E3
```

Both helpers read the serial with `openssl s_client`. The API server and etcd
present the new serials with no restart. That is all the lab measured. It did
not test the controller manager or the scheduler, whose kubeconfig
certificates are read at start. The kubeadm page says to restart the control
plane Pods after a renewal, because dynamic reload is not supported for every
component ([automatic renewal section][kubeadm-certs-auto]).

The documented rule is to run `kubeadm certs renew` on every control plane
node and then restart the static Pods there. To restart one, move its manifest
out of `/etc/kubernetes/manifests`, wait past `fileCheckFrequency` (20 s) for
the kubelet to stop the Pod, then move it back. The lab did not run `renew
all` or restart a Pod this way, so this rule comes from the docs, not from a
run.

### Step 12b: The kubeconfig kind wrote is a copy

kind's kubeconfig holds its own copy of the admin client certificate. Renewing
`/etc/kubernetes/admin.conf` on the node does not change that copy. The first
output line is the copy, and the second is the node's file:

```bash
echo "kubeconfig kind wrote:  $(grep client-certificate-data "$KUBECONFIG" | awk '{print $2}' | openssl base64 -d -A | openssl x509 -noout -serial | sed 's/serial=.*\(........\)$/serial=...\1/')"
echo "admin.conf on the node: $(conf_pem /etc/kubernetes/admin.conf | openssl x509 -noout -serial | sed 's/serial=.*\(........\)$/serial=...\1/')"
docker exec "$CP" cat /etc/kubernetes/admin.conf | sed "s#server: .*#server: $SERVER#" >"$work/admin-renewed.conf"
kubectl --kubeconfig "$work/admin-renewed.conf" auth whoami | head -n 3
```

<!-- gate: output -->
```text
kubeconfig kind wrote:  serial=...698D5120
# ...
admin.conf on the node: serial=...19C7EE4D
# ...
ATTRIBUTE                                           VALUE
Username                                            kubernetes-admin
Groups                                              [kubeadm:cluster-admins system:authenticated]
```

The copy is the old certificate, so it works until that one expires. The lab
copied the node's renewed file, replaced its server line, and asked the API
server who the credential belongs to. The renewed admin.conf authenticates as
`kubernetes-admin` in `kubeadm:cluster-admins`, which is bound to
`cluster-admin`. On a kubeadm cluster you copy the renewed file to
`$HOME/.kube/config` yourself ([the page][kubeadm-certs-copy] says so).

Keep `admin.conf` and `super-admin.conf` off laptops. `super-admin.conf` is in
`system:masters`, which bypasses RBAC. Give people and tools their own
kubeconfig with `kubeadm kubeconfig user`, as the [additional users
section][kc-user] shows.

### Step 13: Feature gates on the running cluster

Every Kubernetes component exposes the gates it knows in the metric
`kubernetes_feature_enabled`, a gauge with a name label and a stage label. The
metric is itself BETA, and the stage label is empty for GA gates ([metrics
reference][metrics]). The script's `gate_list` helper reads the apiserver's
`/metrics`, writes GA for an empty stage, and prints one `name stage value`
row per gate. On the v1.36.4 cluster, before the upgrade, the lab counted the
gates by stage and state:

```bash
gate_list | awk '{print $2, "enabled=" $3}' | sort | uniq -c
```

<!-- gate: output -->
```text
     50 ALPHA enabled=0
     12 BETA enabled=0
     88 BETA enabled=1
     10 DEPRECATED enabled=0
      6 DEPRECATED enabled=1
     76 GA enabled=1
```

The counts add up to 242 gates. Stage does not decide the default: a BETA gate
can default to off, and `SELinuxMount` does. The four gates below show it:

```bash
kubectl get --raw /metrics | grep -E '^kubernetes_feature_enabled\{name="(SELinuxMount|SidecarContainers|VolumeAttributesClass|MultiCIDRServiceAllocator)"'
```

<!-- gate: output -->
```text
kubernetes_feature_enabled{name="MultiCIDRServiceAllocator",stage=""} 1
kubernetes_feature_enabled{name="SELinuxMount",stage="BETA"} 0
kubernetes_feature_enabled{name="SidecarContainers",stage=""} 1
kubernetes_feature_enabled{name="VolumeAttributesClass",stage=""} 1
```

`SELinuxMount` is BETA and off. `SidecarContainers`, `VolumeAttributesClass`
and `MultiCIDRServiceAllocator` have an empty stage, which is the GA label,
and all three are on.

Set gates per component with `--feature-gates`. Each component accepts only
the gates that apply to it, and the [feature gates reference][feature-gates]
gives the Since and Until releases. The lab did not run `--emulated-version`,
which lets a control plane component behave like an older minor release while
the binary is newer. See the [compatibility version page][compat].

### Step 13, continued: A deprecated API in use, found by the metric

An API version can be deprecated and still served. The lab's cluster had
`networking.k8s.io/v1beta1` and `storage.k8s.io/v1beta1` switched on through
`runtimeConfig`, because a built-in beta API that is new since 1.24 is off by
default. The [API overview][api-ver] explains the switch.
On a kubeadm cluster that key becomes an apiserver `--runtime-config` flag
(step 17).

A request for a deprecated version gets a warning, and kubectl prints it:

```bash
kubectl get servicecidrs.v1beta1.networking.k8s.io
```

<!-- gate: output -->
```text
Warning: networking.k8s.io/v1beta1 ServiceCIDR is deprecated in v1.34+, unavailable in v1.37+
NAME         CIDRS          AGE
kubernetes   10.96.0.0/16   26s
```

```bash
kubectl get volumeattributesclasses.v1beta1.storage.k8s.io
```

<!-- gate: output -->
```text
Warning: storage.k8s.io/v1beta1 VolumeAttributesClass is deprecated in v1.34+, unavailable in v1.37+; use storage.k8s.io/v1 VolumeAttributesClass
No resources found
```

The server also counts deprecated requests in
`apiserver_requested_deprecated_apis`, a STABLE metric, with a
`removed_release` label that names the release which stops serving the
version:

```bash
kubectl get --raw /metrics | grep '^apiserver_requested_deprecated_apis{' | sed -E 's/^apiserver_requested_deprecated_apis//'
```

<!-- gate: output -->
```text
{group="",removed_release="",resource="endpoints",subresource="",version="v1"} 1
{group="networking.k8s.io",removed_release="1.37",resource="servicecidrs",subresource="",version="v1beta1"} 1
{group="storage.k8s.io",removed_release="1.37",resource="volumeattributesclasses",subresource="",version="v1beta1"} 1
```

ServiceCIDR and VolumeAttributesClass say `removed_release="1.37"`, so the
version stops being served at 1.37. The Endpoints row has an empty
`removed_release`, so the metric names no removal for it. A series with a
non-empty `removed_release` is a warning that some client still calls a version
the next release stops serving.

Read the metric with two limits in mind. The apiserver only ever sets the gauge
to 1 for a series, so it stays at 1 until the apiserver restarts, and an alert
on it cannot show that you fixed a client. For live traffic, watch the rate of
`apiserver_request_total` for that group, version and resource. The metric also
names no client. The same code path adds the audit annotations
`k8s.io/deprecated` and `k8s.io/removed-release` to each request, so the audit
log tells you which user and client sent it. [08.01][c0801] covers the audit
annotation in its deprecation-policy bullet.

[08.01][c0801] covers the deprecation metric and the checks you run before an
upgrade. [Appendix C][appendix-c] covers the API conventions.

### Step 14: The v1.37.4 binaries, verified and copied into the nodes

The control plane node still runs v1.36.4. Download the v1.37.4 kubeadm and
kubelet binaries for the node's architecture from dl.k8s.io. Check each file
against the `.sha256` file published beside it, then against the pin the
lab script carries. A download can arrive truncated with no error from the
network, and the checksum is how you catch that. The lab hit this once, with
a truncated kubectl-convert download.

The pins for the four files:

- linux/amd64 kubeadm:
  `f1f1220ac7efed54cae24a273207986317677c086f45c0ef95e4359b20bd7acd`
- linux/amd64 kubelet:
  `a5ff029af81e589483737d40bf1e1a755bdee0cc84eebddcb270999cfbe209cf`
- linux/arm64 kubeadm:
  `ca49dc50d601a6bce96417140d8fdd48d6bdadaf8a685c714bd2d8e0221fcc32`
- linux/arm64 kubelet:
  `de1384450c1fb83199883eedfbd747d7722c88d3ba6ea78251cdb606bc1b4fbc`

The published checksums are at the [kubeadm][dl-kubeadm] and
[kubelet][dl-kubelet] paths on dl.k8s.io.

<!-- gate: output -->
```text
kubeadm v1.37.4 linux/amd64: sha256 f1f1220ac7efed54... matches the pin and the published file
kubelet v1.37.4 linux/amd64: sha256 a5ff029af81e5894... matches the pin and the published file
```

The lab's `put_bin` helper copies each binary into the node with `docker cp`,
beside the old file, and then `mv -f` renames it over the old one. The
rename works while the kubelet runs, because a running process keeps the file
it already opened. In the commands below, `$CP` is the control plane node
container.

```bash
put_bin "$CP" kubeadm
```

Ask both binaries for their versions:

```bash
docker exec "$CP" kubeadm version -o short
```

<!-- gate: output -->
```text
v1.37.4
```

```bash
docker exec "$CP" kubelet --version
```

<!-- gate: output -->
```text
Kubernetes v1.36.4
```

kubeadm reports v1.37.4 and the kubelet still reports v1.36.4. The kubelet
keeps the old version until it restarts on the new binary, which the lab does
in a later step. A real node usually takes these binaries from the OS package
repository instead, as the [upgrade guide for Linux nodes][upgrading-nodes]
describes.

### Steps 15 and 16: The images, then kubeadm upgrade plan

Pull the control plane images before the upgrade, so `kubeadm upgrade apply`
does not wait on the network while it changes the control plane.

```bash
docker exec "$CP" kubeadm config images list --kubernetes-version v1.37.4
```

<!-- gate: output -->
```text
registry.k8s.io/kube-apiserver:v1.37.4
registry.k8s.io/kube-controller-manager:v1.37.4
registry.k8s.io/kube-scheduler:v1.37.4
registry.k8s.io/kube-proxy:v1.37.4
registry.k8s.io/coredns/coredns:v1.14.6
registry.k8s.io/pause:3.10.2
registry.k8s.io/etcd:3.7.0-0
```

```bash
docker exec "$CP" kubeadm config images pull --kubernetes-version v1.37.4
```

<!-- gate: output -->
```text
[config/images] Pulled registry.k8s.io/kube-apiserver:v1.37.4
[config/images] Pulled registry.k8s.io/kube-controller-manager:v1.37.4
[config/images] Pulled registry.k8s.io/kube-scheduler:v1.37.4
[config/images] Pulled registry.k8s.io/kube-proxy:v1.37.4
[config/images] Pulled registry.k8s.io/coredns/coredns:v1.14.6
[config/images] Pulled registry.k8s.io/pause:3.10.2
[config/images] Pulled registry.k8s.io/etcd:3.7.0-0
```

The pull took 11 seconds.

Next, ask kubeadm what it would do. `kubeadm upgrade plan` reads the cluster
version and the `kubeadm-config` ConfigMap, then lists each target and the
components it would move.

```bash
docker exec "$CP" kubeadm upgrade plan
```

<!-- gate: output -->
```text
[preflight] Running pre-flight checks.
[upgrade/config] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[upgrade/config] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.
[upgrade] Running cluster health checks
[upgrade] Fetching available versions to upgrade to
[upgrade/versions] Cluster version: 1.36.4
[upgrade/versions] kubeadm version: v1.37.4
[upgrade/versions] Target version: v1.37.4
[upgrade/versions] Latest version in the v1.36 series: v1.36.8
# ...
You can now apply the upgrade by executing the following command:

    kubeadm upgrade apply v1.36.8

_____________________________________________________________________
# ...
Components that must be upgraded manually after you have upgraded the control plane with 'kubeadm upgrade apply':
COMPONENT   NODE                           CURRENT   TARGET
kubelet     p19-07-upgrade-control-plane   v1.36.4   v1.37.4
kubelet     p19-07-upgrade-worker          v1.36.4   v1.37.4

Upgrade to the latest stable version:

COMPONENT                 NODE                           CURRENT   TARGET
kube-apiserver            p19-07-upgrade-control-plane   v1.36.4   v1.37.4
# ...
CoreDNS                                                  v1.14.2   v1.14.6
etcd                      p19-07-upgrade-control-plane   3.6.8-0   3.7.0-0

You can now apply the upgrade by executing the following command:

    kubeadm upgrade apply v1.37.4

_____________________________________________________________________

The table below shows the current state of component configs as understood by this version of kubeadm.
# ...
API GROUP                 CURRENT VERSION   PREFERRED VERSION   MANUAL UPGRADE REQUIRED
kubeproxy.config.k8s.io   v1alpha1          v1alpha1            no
kubelet.config.k8s.io     v1beta1           v1beta1             no
_____________________________________________________________________
```

The plan offers two targets. The first, v1.36.8, is the latest patch of the
minor the cluster runs now. The second, v1.37.4, is the target of this
chapter. The plan also lists the moves that come with it. etcd goes from
3.6.8-0 to 3.7.0-0, and CoreDNS goes from v1.14.2 to v1.14.6. The etcd move
is why you take a snapshot first. [19.06][c1906] covers snapshots and
restore.

The component config table says `no` for both rows under MANUAL UPGRADE
REQUIRED, so the kubelet and kube-proxy configs need no hand work here.

`apply` and `plan` also take a legacy `--config` flag. The
[kubeadm upgrade reference][kubeadm-upgrade-ref] says the upgrade workflow
"was not designed for" using it to reconfigure a cluster, and that there are
reports of unexpected results. Step 17 shows the safer way to change a
setting.

### Step 16b: Deliberate: a second minor in one step

This command asks the v1.37.4 kubeadm to apply v1.38.0. It is a dry run, so it
changes nothing. The refusal is the point, which is why the step is marked
deliberate.

```bash
docker exec "$CP" kubeadm upgrade apply v1.38.0 --dry-run --yes --ignore-preflight-errors=SystemVerification 2>&1 | grep -E '^(error|\[upgrade|\[preflight)|not supported|FATAL' | head -n 12
```

<!-- gate: output -->
```text
[upgrade] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[upgrade] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.
[upgrade/preflight] Running preflight checks
    [WARNING SystemVerification]: failed to parse kernel config: unable to load kernel module: "configs", output: "modprobe: FATAL: Module configs not found in directory /lib/modules/7.0.0-1020-azure\n", err: exit status 1
[preflight] The system verification failed. Printing the output from the verification:
[upgrade] Running cluster health checks
[upgrade/preflight] You have chosen to upgrade the cluster version to "v1.38.0"
[upgrade/versions] Cluster version: v1.36.4
[upgrade/versions] kubeadm version: v1.37.4
error: error execution phase preflight: the version argument is invalid due to these fatal errors:
    - Specified version to upgrade to "v1.38.0" is at least one minor release higher than the kubeadm minor release (38 > 37). Such an upgrade is not supported
```

The last line is the one to read. v1.38.0 is one minor above this kubeadm
binary, so kubeadm refuses. The upgrade docs list the supported moves,
v1.36.x to v1.37.x and v1.37.x to v1.37.y.

The `SystemVerification` warning is a kind-only detail. The kind node has no
`configs` kernel module, so kubeadm cannot read the kernel config and reports
a failure. The first run, without the flag, stopped here with an error. The
lab passes `--ignore-preflight-errors=SystemVerification` to turn that error
into a warning. A real node should pass this check, so do not add the flag to
a production upgrade to get past a failure you have not read.

The [1.35 changelog][cl135] has a second preflight to know about. kubeadm
now reports cgroups v1 as an error for kubelet 1.35 and later, and the
changelog's route to keep cgroups v1 is to ignore the SystemVerification error
and set `failCgroupV1: false` in the kubelet-config ConfigMap before the
upgrade. The lab does not change that setting.

### Steps 17 and 17b: The ConfigMap holds the setting, a hand edit does not

The kind config's `runtimeConfig` key reaches kubeadm as an
`apiServer.extraArgs` entry in the ClusterConfiguration stored in the
`kubeadm-config` ConfigMap. This cluster turns on two beta groups with it.
v1.37.4 stops serving them (step 18b). The entry should go before the
upgrade, so the regenerated manifest does not carry a flag for a version the
new server no longer serves. Find it first:

```bash
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' >cc.yaml; grep -n -A1 'name: runtime-config' cc.yaml
```

<!-- gate: output -->
```text
6:  - name: runtime-config
7-    value: networking.k8s.io/v1beta1=true,storage.k8s.io/v1beta1=true
```

The script removes the entry from a copy of that text with `awk`, wraps the
copy in a merge patch with `jq` and keeps it in `$KC_PATCH`. It then patches
the ConfigMap and counts the lines that still mention the entry:

```bash
kubectl -n kube-system patch cm kubeadm-config --type merge -p "$KC_PATCH"
```

<!-- gate: output -->
```text
configmap/kubeadm-config patched
```

```bash
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | grep -c runtime-config
```

<!-- gate: output -->
```text
0
```

Now the hand edit, which is a deliberate action. kubeadm owns the static Pod
manifests in `/etc/kubernetes/manifests` and rewrites them on every upgrade.
The lab edits the API server manifest anyway, to see what the upgrade does
with the change. This `sed` adds `--request-timeout=90s` after the
`--allow-privileged=true` line:

```bash
docker exec "$CP" sed -i 's/^    - --allow-privileged=true$/&\n    - --request-timeout=90s/' /etc/kubernetes/manifests/kube-apiserver.yaml
```

```bash
docker exec "$CP" grep -n 'request-timeout' /etc/kubernetes/manifests/kube-apiserver.yaml
```

<!-- gate: output -->
```text
17:    - --request-timeout=90s
```

The kubelet watches that directory, so it replaces the API server container
when the file changes. The script waits for that and prints a line saying the
kubelet restarted the API server, but it prints the line whether or not the
wait succeeded, so this chapter does not lean on it. The next step is the
evidence that matters: the upgrade will remove the edit.

Put a setting like this in the kubeadm configuration instead. Use the
ClusterConfiguration `apiServer.extraArgs` entry, or a patches directory
passed with `kubeadm upgrade apply --patches`. The lab did not run the patches
path, so this chapter does not show it working. The flag is in
[apply.go][applygo], and the reconfiguration page is
[kubeadm reconfigure][kubeadm-reconfigure].

The lab removed the stale `runtime-config` entry before it upgraded. It did
not start a v1.37.4 API server with that entry still present, so this chapter
does not say what such a server does with it. The v1.37 changelog lists the
removed feature gates ([CHANGELOG-1.37][cl137]); check a `--feature-gates` or
`--runtime-config` entry against it before you upgrade.

### Steps 17c and 18: kubeadm upgrade diff, then apply

Before the apply, ask kubeadm what it would write. This `diff` is filtered to
the changed lines, and the `creationTimestamp` lines are dropped because they
change on every render.

```bash
docker exec "$CP" kubeadm upgrade diff v1.37.4 2>&1 | grep -E '^[-+] ' | grep -v 'creationTimestamp' | head -n 30
```

<!-- gate: output -->
```text
-    - --request-timeout=90s
-    - --runtime-config=networking.k8s.io/v1beta1=true,storage.k8s.io/v1beta1=true
-    image: registry.k8s.io/kube-apiserver:v1.36.4
+    image: registry.k8s.io/kube-apiserver:v1.37.4
-    image: registry.k8s.io/kube-controller-manager:v1.36.4
+    image: registry.k8s.io/kube-controller-manager:v1.37.4
-    image: registry.k8s.io/kube-scheduler:v1.36.4
+    image: registry.k8s.io/kube-scheduler:v1.37.4
```

The two flag removals are the hand edit and the ConfigMap patch from step 17.
The other lines move three image tags to v1.37.4. Run the diff before every
apply: anything you did not expect to see removed is a change that would have
been lost silently.

Now the apply. `--yes` skips the prompt, and the SystemVerification exception
is the kind-only one from step 16b. The output is long, so left-out lines are
marked with `# ...`.

```bash
docker exec "$CP" kubeadm upgrade apply v1.37.4 --yes --ignore-preflight-errors=SystemVerification
```

<!-- gate: output -->
```text
[upgrade] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[upgrade] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.
[upgrade/preflight] Running preflight checks
    [WARNING SystemVerification]: failed to parse kernel config: unable to load kernel module: "configs", output: "modprobe: FATAL: Module configs not found in directory /lib/modules/7.0.0-1020-azure\n", err: exit status 1
[preflight] The system verification failed. Printing the output from the verification:
KERNEL_VERSION: 7.0.0-1020-azure
OS: Linux
# ...
CGROUPS_IO: enabled
[upgrade] Running cluster health checks
[upgrade/preflight] You have chosen to upgrade the cluster version to "v1.37.4"
[upgrade/versions] Cluster version: v1.36.4
[upgrade/versions] kubeadm version: v1.37.4
[upgrade/preflight] Pulling images required for setting up a Kubernetes cluster
[upgrade/preflight] This might take a minute or two, depending on the speed of your internet connection
[upgrade/preflight] You can also perform this action beforehand using 'kubeadm config images pull'
[upgrade/control-plane] Upgrading your static Pod-hosted control plane to version "v1.37.4" (timeout: 5m0s)...
[upgrade/staticpods] Writing new Static Pod manifests to "/etc/kubernetes/tmp/kubeadm-upgraded-manifests257837550"
[upgrade/staticpods] Preparing for "etcd" upgrade
[upgrade/staticpods] Renewing etcd-server certificate
[upgrade/staticpods] Renewing etcd-peer certificate
[upgrade/staticpods] Renewing etcd-healthcheck-client certificate
[upgrade/staticpods] Moving new manifest to "/etc/kubernetes/manifests/etcd.yaml" and backing up old manifest to "/etc/kubernetes/tmp/kubeadm-backup-manifests-2026-12-12-08-27-38/etcd.yaml"
[upgrade/staticpods] Waiting for the kubelet to restart the component
[upgrade/staticpods] This can take up to 5m0s
[apiclient] Found 1 Pods for label selector component=etcd
[upgrade/staticpods] Component "etcd" upgraded successfully!
[upgrade/etcd] Waiting for etcd to become available
[upgrade/staticpods] Preparing for "kube-apiserver" upgrade
[upgrade/staticpods] Renewing apiserver certificate
[upgrade/staticpods] Renewing apiserver-kubelet-client certificate
[upgrade/staticpods] Renewing front-proxy-client certificate
[upgrade/staticpods] Renewing apiserver-etcd-client certificate
[upgrade/staticpods] Moving new manifest to "/etc/kubernetes/manifests/kube-apiserver.yaml" and backing up old manifest to "/etc/kubernetes/tmp/kubeadm-backup-manifests-2026-12-12-08-27-38/kube-apiserver.yaml"
# ...
[upgrade/staticpods] Component "kube-apiserver" upgraded successfully!
[upgrade/staticpods] Preparing for "kube-controller-manager" upgrade
[upgrade/staticpods] Renewing controller-manager.conf certificate
[upgrade/staticpods] Moving new manifest to "/etc/kubernetes/manifests/kube-controller-manager.yaml" and backing up old manifest to "/etc/kubernetes/tmp/kubeadm-backup-manifests-2026-12-12-08-27-38/kube-controller-manager.yaml"
# ...
[upgrade/staticpods] Component "kube-controller-manager" upgraded successfully!
[upgrade/staticpods] Preparing for "kube-scheduler" upgrade
[upgrade/staticpods] Renewing scheduler.conf certificate
[upgrade/staticpods] Moving new manifest to "/etc/kubernetes/manifests/kube-scheduler.yaml" and backing up old manifest to "/etc/kubernetes/tmp/kubeadm-backup-manifests-2026-12-12-08-27-38/kube-scheduler.yaml"
# ...
[upgrade/staticpods] Component "kube-scheduler" upgraded successfully!
[upgrade/control-plane] The control plane instance for this node was successfully upgraded!
[upload-config] Storing the configuration used in ConfigMap "kubeadm-config" in the "kube-system" Namespace
[kubelet] Creating a ConfigMap "kubelet-config" in namespace kube-system with the configuration for the kubelets in the cluster
[upgrade/kubeconfig] The kubeconfig files for this node were successfully upgraded!
W1212 08:30:07.582953    4276 postupgrade.go:105] Using temporary directory /etc/kubernetes/tmp/kubeadm-kubelet-config-2026-12-12-08-30-07 for kubelet config. To override it set the environment variable KUBEADM_UPGRADE_DRYRUN_DIR
[upgrade] Backing up kubelet config file to /etc/kubernetes/tmp/kubeadm-kubelet-config-2026-12-12-08-30-07/config.yaml
[patches] Applied patch of type "application/strategic-merge-patch+json" to target "kubeletconfiguration"
[kubelet-start] Writing kubelet configuration to file "/var/lib/kubelet/config.yaml"
[upgrade/kubelet-config] The kubelet configuration for this node was successfully upgraded!
[upgrade/bootstrap-token] Configuring bootstrap token and cluster-info RBAC rules
[bootstrap-token] Configured RBAC rules to allow Node Bootstrap tokens to get nodes
[bootstrap-token] Configured RBAC rules to allow Node Bootstrap tokens to post CSRs in order for nodes to get long term certificate credentials
[bootstrap-token] Configured RBAC rules to allow the csrapprover controller automatically approve CSRs from a Node Bootstrap Token
[bootstrap-token] Configured RBAC rules to allow certificate rotation for all node client certificates in the cluster
[bootstrap-token] Configured RBAC rules to allow the API server kubelet client certificate to access the kubelet API
[addons] Applied essential addon: CoreDNS
[addons] Applied essential addon: kube-proxy

[upgrade] SUCCESS! A control plane node of your cluster was upgraded to "v1.37.4".

[upgrade] Now please proceed with upgrading the rest of the nodes by following the right order.
exit=0
kubeadm upgrade apply took 201 seconds
```

kubeadm moves etcd first, then the API server, the controller manager and the
scheduler. Each static Pod gets a new manifest, and the kubelet restarts it.
Every component renews its certificates on the way. The output says each
restart can take up to 5m0s. After the components, kubeadm writes the kubelet
configuration and the bootstrap RBAC, then applies the CoreDNS and kube-proxy
addons. The recorded run exited with 0 after 201 seconds.

Since v1.28, kubeadm checks whether all control plane instances are upgraded
before it upgrades the addons. With one control plane node the check is
trivially true, so `apply` upgrades them. On an HA cluster the first `apply`
skips CoreDNS and kube-proxy, and whichever control plane node finishes last
applies them.
The lab does not touch the CNI (kindnet). The kubeadm docs say the CNI is
upgraded by hand, under its own instructions.

The docs say apply rolls back if a component does not come up. It is also
idempotent, so a run that died partway can be run again, and `kubeadm upgrade
apply --force` reruns it without a version change. The lab never triggered a
failure, so none of this is shown working. The
[recovery section][kubeadm-recover] of the upgrade docs has the steps.

Check the result. The API server is at v1.37.4 and the nodes have not moved:

```bash
kubectl version
```

<!-- gate: output -->
```text
Client Version: v1.37.2
Kustomize Version: v5.8.1
Server Version: v1.37.4
```

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
```

<!-- gate: output -->
```text
NAME                           KUBELET   RUNTIME              OS
p19-07-upgrade-control-plane   v1.36.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
p19-07-upgrade-worker          v1.36.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
```

The client and server are the same minor, so kubectl is in the supported
skew. The kubelets move in a later step.

```bash
docker exec "$CP" ls /etc/kubernetes/tmp
```

<!-- gate: output -->
```text
kubeadm-backup-etcd-2026-12-12-08-27-38
kubeadm-backup-manifests-2026-12-12-08-27-38
kubeadm-kubelet-config-2026-12-12-08-30-07
kubeadm-upgrade-apply-dryrun2507236723
```

kubeadm leaves these directories behind, and it does not clear them. The
manifests backup holds the old static Pod files, including the hand-edited
API server manifest. The kubelet-config directory holds the `config.yaml` that
was replaced. The `dryrun` directory probably comes from the dry run in
step 16b, though its name alone does not prove that. Remove them by hand
once you no longer need them.

### Step 18b: The beta APIs are gone

Once v1.37.4 serves the cluster, the two v1beta1 groups that step 6 switched
on are no longer in the API. The grep prints the groups that match
`networking.k8s.io/v1` or `storage.k8s.io/v1`. The `|| true` keeps the
pipeline from failing when grep finds nothing.

```bash
kubectl api-versions | grep -E '^(networking|storage).k8s.io/v1' || true
```

<!-- gate: output -->
```text
networking.k8s.io/v1
storage.k8s.io/v1
```

Ask for one of those resources under its v1beta1 name, and the server says
the resource type does not exist:

```bash
kubectl get servicecidrs.v1beta1.networking.k8s.io
```

<!-- gate: output -->
```text
error: the server doesn't have a resource type "servicecidrs" in group "v1beta1.networking.k8s.io"
```

```bash
kubectl get volumeattributesclasses.v1beta1.storage.k8s.io
```

<!-- gate: output -->
```text
error: the server doesn't have a resource type "volumeattributesclasses" in group "v1beta1.storage.k8s.io"
```

The same resource is served at its GA version. The v1 ServiceCIDR answers:

```bash
kubectl get servicecidrs
```

<!-- gate: output -->
```text
NAME         CIDRS          AGE
kubernetes   10.96.0.0/16   4m52s
```

The API server manifest no longer has the stale flags. The count is zero for
both `runtime-config` and `request-timeout`:

```bash
docker exec "$CP" grep -c -e runtime-config -e request-timeout /etc/kubernetes/manifests/kube-apiserver.yaml
```

<!-- gate: output -->
```text
0
```

The upstream source marks networking.k8s.io/v1beta1 ServiceCIDR and IPAddress,
and storage.k8s.io/v1beta1 VolumeAttributesClass, as deprecated in 1.34 and
removed in 1.37. The [deprecation policy][dep] explains why a beta version
can go away like this, and the [v1.37.4 API tree][api-lifecycle] has the
lifecycle functions. Anything that still names these versions will not find
them on v1.37.4, so look for them before the upgrade, with the metric of step
13 and the file scans of steps 2 to 5. [08.01][c0801] covers the audit
against a live cluster.

### Step 19: Which certificates the upgrade renewed

The script saves the `cert_table` listing twice, once before the upgrade and
once after it, and diffs the two files. The first listing was saved after the
hand renewals of step 12, so the `<` rows show those three serials. All eight
rows changed, which includes the five certificates step 12 left alone.

```bash
diff "$work/certs-before.txt" "$work/certs-after.txt"
```

<!-- gate: output -->
```text
1,8c1,8
< apiserver                  serial=...9CE8CEA8 notAfter=Dec 12 08:25:45 2027 GMT 
< apiserver-kubelet-client   serial=...608A2C60 notAfter=Dec 12 08:25:16 2027 GMT 
< etcd/server                serial=...9861F7E3 notAfter=Dec 12 08:25:45 2027 GMT 
< front-proxy-client         serial=...1E68ADD8 notAfter=Dec 12 08:25:16 2027 GMT 
< admin.conf                 serial=...19C7EE4D notAfter=Dec 12 08:25:45 2027 GMT 
< super-admin.conf           serial=...68793230 notAfter=Dec 12 08:25:16 2027 GMT 
< controller-manager.conf    serial=...9F94C219 notAfter=Dec 12 08:25:16 2027 GMT 
< scheduler.conf             serial=...0DA26773 notAfter=Dec 12 08:25:16 2027 GMT 
---
> apiserver                  serial=...9159E042 notAfter=Dec 12 08:26:51 2027 GMT 
> apiserver-kubelet-client   serial=...A5D7EE07 notAfter=Dec 12 08:26:51 2027 GMT 
> etcd/server                serial=...B5F7E66D notAfter=Dec 12 08:26:51 2027 GMT 
> front-proxy-client         serial=...AF9A6139 notAfter=Dec 12 08:26:51 2027 GMT 
> admin.conf                 serial=...4C87857D notAfter=Dec 12 08:26:51 2027 GMT 
> super-admin.conf           serial=...7B8C5D7A notAfter=Dec 12 08:26:51 2027 GMT 
> controller-manager.conf    serial=...DE9B327F notAfter=Dec 12 08:26:51 2027 GMT 
> scheduler.conf             serial=...CF88656C notAfter=Dec 12 08:26:51 2027 GMT 
```

The apply log shows three more renewals that the table does not list: the
etcd peer and health check certificates, and the apiserver-etcd-client
certificate. `super-admin.conf` is the break-glass credential. It is in
`system:masters` and bypasses RBAC, and the upgrade renewed it with the rest.
Do not share it, and read the [kubeconfig section][kc-user] of the
certificate page for the other kubeconfig files.

The kubelet's client certificate did not change. The kubelet rotates it
itself, and kubeadm does not list it. The first line below is from the saved
listing before the upgrade and the second is from after it:

```bash
grep -h 'kubelet client' "$work/certs-before.txt" "$work/certs-after.txt"
```

<!-- gate: output -->
```text
kubelet client (rotates)   serial=...9FE3E554 notAfter=Dec 12 08:25:16 2027 GMT 
kubelet client (rotates)   serial=...9FE3E554 notAfter=Dec 12 08:25:16 2027 GMT 
```

Next, kubeadm's own expiry view. `head -n 12` keeps the first lines.

```bash
docker exec "$CP" kubeadm certs check-expiration | head -n 12
```

<!-- gate: output -->
```text
[check-expiration] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[check-expiration] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.

CERTIFICATE                EXPIRES                  RESIDUAL TIME   CERTIFICATE AUTHORITY   EXTERNALLY MANAGED
admin.conf                 Dec 12, 2027 08:26 UTC   364d            ca                      no      
apiserver                  Dec 12, 2027 08:26 UTC   364d            ca                      no      
apiserver-etcd-client      Dec 12, 2027 08:26 UTC   364d            etcd-ca                 no      
apiserver-kubelet-client   Dec 12, 2027 08:26 UTC   364d            ca                      no      
controller-manager.conf    Dec 12, 2027 08:26 UTC   364d            ca                      no      
etcd-healthcheck-client    Dec 12, 2027 08:26 UTC   364d            etcd-ca                 no      
etcd-peer                  Dec 12, 2027 08:26 UTC   364d            etcd-ca                 no      
etcd-server                Dec 12, 2027 08:26 UTC   364d            etcd-ca                 no      
```

The kubelet's own certificates sit under `/var/lib/kubelet/pki`:

```bash
docker exec "$CP" ls /var/lib/kubelet/pki
```

<!-- gate: output -->
```text
kubelet-client-2026-12-12-08-25-18.pem
kubelet-client-current.pem
kubelet.crt
kubelet.key
```

The upgrade recreated the etcd container, which is a minute old with attempt 0.
Step 24 shows that it runs the 3.7.0-0 image from the plan in step 16:

```bash
docker exec "$CP" crictl ps --name etcd
```

<!-- gate: output -->
```text
CONTAINER           IMAGE               CREATED              STATE               NAME                ATTEMPT             POD ID              POD                                 NAMESPACE
77ddeb57c13b7       270fbeb697171       About a minute ago   Running             etcd                0                   e93ac908d72c2       etcd-p19-07-upgrade-control-plane   kube-system
```

Compare the serial on disk with the one etcd presents on its port:

```bash
docker exec "$CP" cat /etc/kubernetes/pki/etcd/server.crt | openssl x509 -noout -serial -dates
```

<!-- gate: output -->
```text
serial=027D0DAAB5F7E66D
notBefore=Dec 12 08:21:51 2026 GMT
notAfter=Dec 12 08:26:51 2027 GMT
```

```bash
docker exec "$CP" sh -c 'echo | openssl s_client -connect 127.0.0.1:2379 2>/dev/null | openssl x509 -noout -serial'
```

<!-- gate: output -->
```text
serial=027D0DAAB5F7E66D
```

The serials match, so the running etcd serves the renewed certificate.

The rule from these tables: the upgrade renews the certificates kubeadm
manages on each control plane node, and not the kubelet's client certificate.
Both `kubeadm upgrade apply` and `kubeadm upgrade node` renew them, unless you
pass `--certificate-renewal=false` to opt out ([upgrade
reference][kubeadm-upgrade-ref]). The lab ran `upgrade node` only on the
worker, which has no kubeadm-managed certificates to renew, so it did not see
`node` renew anything on a control plane node.

Client certificates that kubeadm makes last one year. The [certificate
page][kubeadm-certs] says that if you upgrade regularly, "less than 1 year in
between each upgrade", kubeadm keeps the cluster's certificates up to date.
Upgrade at least that often, and the renewal that comes with each upgrade
keeps the certificates from expiring.


### Step 20: The feature gates that moved

A gate that moves or leaves can change behaviour with no manifest change.
Count the gates before the upgrade and after it, diff them, and read each
changed row against the Urgent Upgrade Notes. Do this on staging first. The
lab reads the `kubernetes_feature_enabled` metric again through `gate_list`
and keeps two files, one from before the upgrade and one from after. Each row
holds a gate's name, its stage and its enabled value. The commands below
compare the files by gate name.

```bash
echo "gates before: $(wc -l <"$work/gates-before.txt" | tr -d ' '), after: $(wc -l <"$work/gates-after.txt" | tr -d ' ')"
```

<!-- gate: output -->
```text
gates before: 242, after: 254
```

The count went from 242 to 254: 25 gates left and 37 arrived. Several of the
gates that left are removed gates in [CHANGELOG-1.37][cl137], among them
SidecarContainers, RetryGenerateName, BtreeWatchCache,
OrderedNamespaceDeletion, APIServerTracing, ConsistentListFromCache,
AnyVolumeDataSource, PreventStaticPodAPIReferences,
RelaxedDNSSearchValidation, GangScheduling and WorkloadAwarePreemption. The
lab matched only those names against the changelog and did not look up the
other gates in the list. Do that for each name before you sign off. The
metric tells you a gate is gone. The changelog tells you what that means for
your workloads.

```bash
echo "gone in v1.37.4: $(comm -23 "$work/g-b" "$work/g-a" | tr '\n' ' ' | fold -s -w 70)"
```

<!-- gate: output -->
```text
gone in v1.37.4: APIServerTracing AnonymousAuthConfigurableEndpoints 
AnyVolumeDataSource AuthorizeNodeWithSelectors AuthorizeWithSelectors 
BtreeWatchCache ConsistentListFromCache GangScheduling 
JobBackoffLimitPerIndex JobPodReplacementPolicy JobSuccessPolicy 
LogarithmicScaleDown OrderedNamespaceDeletion PodLifecycleSleepAction 
PodLifecycleSleepActionAllowZero PreventStaticPodAPIReferences 
RelaxedDNSSearchValidation ResilientWatchCacheInitialization 
RetryGenerateName SchedulerQueueingHints SidecarContainers 
StreamingCollectionEncodingToJSON 
StreamingCollectionEncodingToProtobuf 
StructuredAuthenticationConfiguration WorkloadAwarePreemption 
```

```bash
echo "new in v1.37.4: $(comm -13 "$work/g-b" "$work/g-a" | tr '\n' ' ' | fold -s -w 70)"
```

<!-- gate: output -->
```text
new in v1.37.4: APIServerWebhookAuthenticationToken AtomicWriteVolumeUserFields 
CompositePodGroup ConsistentListFromCacheSkipTimeoutFallback 
DRADerivedAttributes DRADeviceCompatibilityGroups 
DRAFractionalCapacityRange DRAOptionalNodeOperations 
DRAPartitionableDevicesType DefaultPodSysctls EmptyDirVolumeMode 
EtcdRangeStream EvictionRequestAPI 
ExcludeAdmissionWebhookVirtualResources GRPCContainerProbeTLS 
H2CContainerProbe HPAGeneration HPAOptimizedSelectorStore 
HugepageAwareEviction InPlacePodVerticalScalingMemoryBackedVolumes 
InPlacePodVerticalScalingSchedulerPreemption 
InterPodAffinityHostnameFastPath KubeProxyIPVS 
KubeProxyNFTablesLocalhostNodePorts KubeletAllocatedPodsEndpoint 
NFTablesNetlink NodeControllerLeaseCircuitBreaker 
NodeLifecycleConditions PodGroupPreemptionPolicy 
PodLevelResourcesFixDefaulting PodLevelResourcesFixKubeletQOSClass 
SchedulerPreQueueingHints StaleControllerConsistencyHPA 
StatefulSetRecreateStrategy VolumeBindMountOptions 
WatchListCompression WebhookRoundTripLoadBalancing 
```

The stage moves matter more than the counts. The lab's join lists the gates
whose stage or enabled value changed. Three of the moves are worth a read
before the bump: `SELinuxMount`, `ClusterTrustBundle` and
`PodCertificateRequest` each went from BETA and off to GA and on.

```bash
join -j1 "$work/gates-before.txt" "$work/gates-after.txt" | awk '$2 != $4 || $3 != $5 {print $1": "$2" enabled="$3" -> "$4" enabled="$5}' | head -n 30
```

<!-- gate: output -->
```text
AllowUnsafeMalformedObjectDeletion: ALPHA enabled=0 -> BETA enabled=1
ClusterTrustBundle: BETA enabled=0 -> GA enabled=1
ClusterTrustBundleProjection: BETA enabled=0 -> GA enabled=1
ConcurrentWatchObjectDecode: BETA enabled=0 -> BETA enabled=1
DRADeviceTaintRules: BETA enabled=0 -> GA enabled=1
DRADeviceTaints: BETA enabled=1 -> GA enabled=1
DRAExtendedResource: BETA enabled=1 -> GA enabled=1
DRAResourceClaimDeviceStatus: BETA enabled=1 -> GA enabled=1
DRAWorkloadResourceClaims: ALPHA enabled=0 -> BETA enabled=0
GenericWorkload: ALPHA enabled=0 -> BETA enabled=0
HPAConfigurableTolerance: BETA enabled=1 -> GA enabled=1
HPAScaleToZero: ALPHA enabled=0 -> BETA enabled=1
HostnameOverride: BETA enabled=1 -> GA enabled=1
InPlacePodVerticalScalingInitContainers: BETA enabled=1 -> GA enabled=1
KubeletInUserNamespace: ALPHA enabled=0 -> BETA enabled=1
ManifestBasedAdmissionControlConfig: ALPHA enabled=0 -> BETA enabled=1
MaxUnavailableStatefulSet: BETA enabled=0 -> BETA enabled=1
MemoryQoS: ALPHA enabled=0 -> BETA enabled=1
NativeHistograms: ALPHA enabled=0 -> BETA enabled=1
NodeDeclaredFeatures: BETA enabled=1 -> GA enabled=1
PLEGOnDemandRelist: BETA enabled=1 -> GA enabled=1
PersistentVolumeClaimUnusedSinceTime: ALPHA enabled=0 -> BETA enabled=1
PodAndContainerStatsFromCRI: ALPHA enabled=0 -> BETA enabled=0
PodCertificateRequest: BETA enabled=0 -> GA enabled=1
PodLevelResourceManagers: ALPHA enabled=0 -> BETA enabled=0
PodReadyToStartContainersCondition: BETA enabled=1 -> GA enabled=1
PodsAPI: ALPHA enabled=0 -> BETA enabled=1
RelaxedServiceNameValidation: BETA enabled=1 -> GA enabled=1
SELinuxMount: BETA enabled=0 -> GA enabled=1
StorageCapacityScoring: ALPHA enabled=0 -> BETA enabled=1
```

That join is capped. `head -n 30` keeps 30 rows, and this run printed 30, so
more gates may have changed than the list shows. The gone and new lists are
not capped. Before you sign off the diff, run the join again without the
`head`.

`SELinuxMount` is the row to read first. The CHANGELOG-1.37 note says the GA
gate may break workloads on SELinux nodes, and tells you to find the problem
workloads on the v1.36 cluster before the upgrade, then fix them or opt out.
Do that check on the v1.36 cluster, before the control plane moves. Read the
SELinux warning events, and read the controller metric
`selinux_warning_controller_selinux_volume_conflict`. Fix each conflicting Pod,
or set `securityContext.seLinuxChangePolicy` on it as the blog describes. kind
nodes have no SELinux, so the lab did not run any of this and cannot show the
change. The write-up is upstream:
[Breaking changes in SELinux volume labeling][selinux-blog]. The 1.37 list of
things to check by hand, with the EKS upgrade steps, is in the "Hunt for
deprecated APIs" step of [14.02][c1402]. It is not repeated here.

### Steps 21 to 23: The kubelets: drain, swap, restart, uncordon

The control plane moves first and the kubelets follow. A kubelet may be up to
three minors older than the API server. With kube-apiserver at v1.37.4 the
supported kubelets run from 1.37 down to 1.34, per the
[version skew policy][skew]. The lab held both kubelets at v1.36.4 while the
control plane moved to v1.37.4 (step 21). That is inside the window. A kubelet
at 1.33 or older would be outside it, and so would a kubelet newer than the
API server.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion
```

<!-- gate: output -->
```text
NAME                           KUBELET
p19-07-upgrade-control-plane   v1.36.4
p19-07-upgrade-worker          v1.36.4
```

```bash
kubectl -n "$NS" get pods
```

<!-- gate: output -->
```text
NAME                  READY   STATUS    RESTARTS   AGE
web-9797ff4bb-drfv5   1/1     Running   0          4m31s
```

Start with the control plane node (step 22). Drain it first, so that its Pods
move before the kubelet restarts. The flags matter. `--ignore-daemonsets`
leaves the DaemonSet Pods (kindnet and kube-proxy) where they are.
`--delete-emptydir-data` evicts Pods that use `emptyDir` volumes, and their
scratch data goes with them, so check that the data is disposable before you
pass it. `--timeout=180s` bounds the wait.

```bash
kubectl drain "$CP" --ignore-daemonsets --delete-emptydir-data --timeout=180s
```

<!-- gate: output -->
```text
node/p19-07-upgrade-control-plane cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/kindnet-tjmpr
evicting pod local-path-storage/local-path-provisioner-56c4685b7c-c45tb
evicting pod kube-system/coredns-589f44dc88-7lx8g
evicting pod kube-system/coredns-589f44dc88-fscc4
pod/local-path-provisioner-56c4685b7c-c45tb evicted
pod/coredns-589f44dc88-7lx8g evicted
pod/coredns-589f44dc88-fscc4 evicted
node/p19-07-upgrade-control-plane drained
```

The warning names only kindnet here. A drain lists the DaemonSet Pods present
on the node at that moment, and the cause of the difference was not traced;
the worker's drain below names both. CoreDNS and local-path-provisioner
left the control plane, and the worker was the only node still open to them. Next, swap the kubelet binary, restart the
kubelet unit inside the node container, and check the version. `put_bin` is
the script's helper that copies a binary into a node:

```bash
put_bin "$CP" kubelet
```

```bash
docker exec "$CP" systemctl restart kubelet
```

```bash
docker exec "$CP" kubelet --version
```

<!-- gate: output -->
```text
Kubernetes v1.37.4
```

```bash
kubectl get nodes
```

<!-- gate: output -->
```text
NAME                           STATUS                     ROLES           AGE     VERSION
p19-07-upgrade-control-plane   Ready,SchedulingDisabled   control-plane   5m3s    v1.37.4
p19-07-upgrade-worker          Ready                      <none>          4m53s   v1.36.4
```

The control plane node reports v1.37.4 and is Ready. It stays
`SchedulingDisabled` because the drain cordoned it, while the worker still
runs v1.36.4. Uncordon the node once its kubelet is back:

```bash
kubectl uncordon "$CP"
```

<!-- gate: output -->
```text
node/p19-07-upgrade-control-plane uncordoned
```

The worker follows the order in the [Linux nodes upgrade
page][upgrading-nodes] (step 23): upgrade kubeadm, run `kubeadm upgrade node`,
drain, upgrade the kubelet, uncordon. `kubeadm upgrade node` writes the local
kubelet configuration, so the new kubelet reads a config that matches its
version.

```bash
put_bin "$WK" kubeadm
```

```bash
docker exec "$WK" kubeadm version -o short
```

<!-- gate: output -->
```text
v1.37.4
```

```bash
docker exec "$WK" kubeadm upgrade node --ignore-preflight-errors=SystemVerification
```

<!-- gate: output -->
```text
[upgrade] Reading configuration from the "kubeadm-config" ConfigMap in namespace "kube-system"...
[upgrade] Use 'kubeadm init phase upload-config kubeadm --config your-config-file' to re-upload it.
[upgrade/preflight] Running pre-flight checks
[preflight] The system verification failed. Printing the output from the verification:
KERNEL_VERSION: 7.0.0-1020-azure
OS: Linux
# ...
    [WARNING SystemVerification]: failed to parse kernel config: unable to load kernel module: "configs", output: "modprobe: FATAL: Module configs not found in directory /lib/modules/7.0.0-1020-azure\n", err: exit status 1
[upgrade/preflight] Skipping prepull. Not a control plane node.
[upgrade/control-plane] Skipping phase. Not a control plane node.
[upgrade/kubeconfig] Skipping phase. Not a control plane node.
W1212 08:30:24.038933    1248 postupgrade.go:105] Using temporary directory /etc/kubernetes/tmp/kubeadm-kubelet-config-2026-12-12-08-30-24 for kubelet config. To override it set the environment variable KUBEADM_UPGRADE_DRYRUN_DIR
[upgrade] Backing up kubelet config file to /etc/kubernetes/tmp/kubeadm-kubelet-config-2026-12-12-08-30-24/config.yaml
[patches] Applied patch of type "application/strategic-merge-patch+json" to target "kubeletconfiguration"
[kubelet-start] Writing kubelet configuration to file "/var/lib/kubelet/config.yaml"
[upgrade/kubelet-config] The kubelet configuration for this node was successfully upgraded!
[upgrade/addon] Skipping the addon/coredns phase. Not a control plane node.
[upgrade/addon] Skipping the addon/kube-proxy phase. Not a control plane node.
```

The `--ignore-preflight-errors=SystemVerification` flag is a kind workaround.
On a kind node the check cannot read the kernel config, so it fails. On a real
worker, do not add the flag by habit. Find out why the check fails there
first. The output also shows what `node` does on a worker: it skips the control
plane phases and the addons, and writes the kubelet configuration.

Now drain the worker. This is the step with the cost:

```bash
kubectl drain "$WK" --ignore-daemonsets --delete-emptydir-data --timeout=180s
```

<!-- gate: output -->
```text
node/p19-07-upgrade-worker cordoned
Warning: ignoring DaemonSet-managed Pods: kube-system/kindnet-slsn5, kube-system/kube-proxy-gczjs
evicting pod p19-07-app/web-9797ff4bb-drfv5
pod/web-9797ff4bb-drfv5 evicted
node/p19-07-upgrade-worker drained
```

### Step 23b: One worker means the app waits

The drain evicted the web Pod, and with one worker it had nowhere to go. The
control plane node carries a taint that the web Pod does not tolerate, and the
drained worker is unschedulable. The Pod sits in `Pending` until the worker
comes back.

```bash
kubectl -n "$NS" get pods
```

<!-- gate: output -->
```text
NAME                  READY   STATUS    RESTARTS   AGE
web-9797ff4bb-m6n88   0/1     Pending   0          31s
```

```bash
kubectl -n "$NS" get events --field-selector reason=FailedScheduling -o custom-columns=REASON:.reason,MESSAGE:.message | cut -c1-150 | head -n 3
```

<!-- gate: output -->
```text
REASON             MESSAGE
FailedScheduling   0/2 nodes are available: 1 node(s) had untolerated taint(s), 1 node(s) were unschedulable. preemption: 0/2 nodes are available: 2 P
```

A PodDisruptionBudget limits how many Pods a drain may evict. It cannot make a
node appear. This lab set no budget, so the eviction went through. With one
replica and `minAvailable: 1`, the eviction API refuses the eviction instead,
and the drain retries until its `--timeout` and then fails, with the Pod still
Running. The budget protects the Pod and blocks the upgrade, so it trades
downtime for a blocked upgrade. Fix the capacity, not the budget. The budget
side of a drain is in [08.01][c0801], in its drain step, and in the
planned-maintenance section of [19.04][c1904]. Run a second worker, or
schedule the drain for a window the app can spend unavailable, and write that
window into the plan. The [safe drain page][safe-drain] covers the same rules.

Finish the worker: swap the kubelet, restart it, check the version, uncordon,
and wait for the web Pod.

```bash
put_bin "$WK" kubelet
```

```bash
docker exec "$WK" systemctl restart kubelet
```

```bash
docker exec "$WK" kubelet --version
```

<!-- gate: output -->
```text
Kubernetes v1.37.4
```

```bash
kubectl uncordon "$WK"
```

<!-- gate: output -->
```text
node/p19-07-upgrade-worker uncordoned
```

```bash
kubectl -n "$NS" wait --for=condition=Ready pod -l app=web --timeout=180s
```

<!-- gate: output -->
```text
pod/web-9797ff4bb-m6n88 condition met
```

The script then printed its own measurement: the web Pod was away for about
55 seconds of the worker's upgrade. That figure is one run on one runner. The
Pod was Pending from the eviction until the kubelet came back and the node was
uncordoned, so the time depends on how long each step took.

### Step 24: The result

Check the node versions, the runtime and the system Pods. The control plane
node and the worker both report v1.37.4.

```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,KUBELET:.status.nodeInfo.kubeletVersion,RUNTIME:.status.nodeInfo.containerRuntimeVersion,OS:.status.nodeInfo.osImage
```

<!-- gate: output -->
```text
NAME                           KUBELET   RUNTIME              OS
p19-07-upgrade-control-plane   v1.37.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
p19-07-upgrade-worker          v1.37.4   containerd://2.3.4   Debian GNU/Linux 13 (trixie)
```

```bash
kubectl -n kube-system get pods -o custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image
```

<!-- gate: output -->
```text
NAME                                                   IMAGE
coredns-559f6c778d-qsvfb                               registry.k8s.io/coredns/coredns:v1.14.6
coredns-559f6c778d-xzgxf                               registry.k8s.io/coredns/coredns:v1.14.6
etcd-p19-07-upgrade-control-plane                      registry.k8s.io/etcd:3.7.0-0
kindnet-slsn5                                          docker.io/kindest/kindnetd:v20260820-69b56db7
kindnet-tjmpr                                          docker.io/kindest/kindnetd:v20260820-69b56db7
kube-apiserver-p19-07-upgrade-control-plane            registry.k8s.io/kube-apiserver:v1.37.4
kube-controller-manager-p19-07-upgrade-control-plane   registry.k8s.io/kube-controller-manager:v1.37.4
kube-proxy-cs7sp                                       registry.k8s.io/kube-proxy:v1.37.4
kube-proxy-xrxlt                                       registry.k8s.io/kube-proxy:v1.37.4
kube-scheduler-p19-07-upgrade-control-plane            registry.k8s.io/kube-scheduler:v1.37.4
```

The control plane images are v1.37.4. etcd moved to 3.7.0-0, and CoreDNS is
v1.14.6. kindnet is the kind CNI, and its tag is the same as in step 7, so it
did not change in the upgrade. kubeadm does not upgrade the CNI. The web Pod
is back:

```bash
kubectl -n "$NS" get pods
```

<!-- gate: output -->
```text
NAME                  READY   STATUS    RESTARTS   AGE
web-9797ff4bb-m6n88   1/1     Running   0          34s
```

The script ends with three checks and prints their result:

<!-- gate: output -->
```text
check: both nodes report v1.37.4: ok
check: the API server reports v1.37.4: ok
check: the web Deployment is Available again: ok
```

The final summary line of the run reads "checks failed: 0".

### Step 25: What --upload-certs leaves in the cluster

A second control plane needs the shared control plane certificates, which
include the CA keys and the service account keys. `kubeadm init
--upload-certs` stores them in a Secret, encrypted with a key that kubeadm
prints once. The lab ran the phase on its own, as a deliberate action, so that
the output shows what the Secret holds. It deleted the Secret again at the end
of the step. Do this only on a cluster you own, and never leave the Secret in
place.

```bash
docker exec "$CP" kubeadm init phase upload-certs --upload-certs | sed -E 's/^[0-9a-f]{64}$/<certificate key: 64 hex digits, not shown>/'
```

<!-- gate: output -->
```text
[upload-certs] Storing the certificates in Secret "kubeadm-certs" in the "kube-system" Namespace
[upload-certs] Using certificate key:
<certificate key: 64 hex digits, not shown>
```

The `sed` in the command replaces the printed key with a placeholder. Keep it
that way in your own runs. Treat the key as a password, and keep it out of
logs and tickets.

The Secret's keys are below. Four of them are private keys: `ca.key`,
`etcd-ca.key`, `front-proxy-ca.key` and `sa.key`. Reading this Secret gives
access to the CA private keys, so limit who can read Secrets in `kube-system`.
The RBAC basics are in [05.01][c0501].

```bash
kubectl -n kube-system get secret kubeadm-certs -o json | jq -r '.data | keys | join(" ")'
```

<!-- gate: output -->
```text
ca.crt ca.key etcd-ca.crt etcd-ca.key front-proxy-ca.crt front-proxy-ca.key sa.key sa.pub
```

The Secret is owned by a bootstrap-token Secret, and that token expires. The
lab read both. The first command prints the owner's name with its id hidden.
The second prints the token's expiry beside the clock:

```bash
OWNER=$(kubectl -n kube-system get secret kubeadm-certs -o jsonpath='{.metadata.ownerReferences[0].name}'); echo "owner: ${OWNER%%-*}-token-<id>"
```

<!-- gate: output -->
```text
owner: bootstrap-token-<id>
```

```bash
echo "the token that owns it expires: $(kubectl -n kube-system get secret "$OWNER" -o jsonpath='{.data.expiration}' | openssl base64 -d -A)"; date -u +'now:                           %FT%TZ'
```

<!-- gate: output -->
```text
the token that owns it expires: 2026-12-12T10:31:18Z
now:                           2026-12-12T08:31:18Z
```

The expiry in the lab was two hours after the Secret was made. The
[high availability page][ha-kubeadm] says the `kubeadm-certs` Secret and the
decryption key expire after two hours. The two-hour value is the constant
`DefaultCertTokenDuration` in [constants.go at v1.37.4][kubeadm-constants]. The
lab deleted the owner token and the Secret together, which is what you do once
the joins are done:

```bash
kubectl -n kube-system delete secret "$OWNER" kubeadm-certs --ignore-not-found | sed -E 's/bootstrap-token-[a-z0-9]+/bootstrap-token-<id>/'
```

<!-- gate: output -->
```text
secret "bootstrap-token-<id>" deleted from kube-system namespace
secret "kubeadm-certs" deleted from kube-system namespace
```

This step is a read-through of the join, not a join. The lab has one control
plane, so no second node joined with this Secret. The HA steps are in "Cited,
not run" below.

### Step 26: What it used

The lab measured the two node containers while it ran. The control plane node
used more memory than the worker, as expected: it runs etcd, the API server,
the controller manager and the scheduler.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' "$CP" "$WK"
```

<!-- gate: output -->
```text
NAME                           MEM USAGE / LIMIT     CPU %
p19-07-upgrade-control-plane   597.7MiB / 15.61GiB   6.32%
p19-07-upgrade-worker          127.2MiB / 15.61GiB   1.00%
```

The kernel's pressure stall information (PSI) for memory, read once at the end
of the run, is the runner host's, because a kind node shares the host kernel:

```bash
cat /proc/pressure/memory 2>/dev/null || echo 'no /proc/pressure/memory on this host'
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=243
full avg10=0.00 avg60=0.00 avg300=0.00 total=185
```

The two containers' memory, summed and sampled every 10 seconds, peaked at
731 MiB over 29 samples. That is a figure from a 16 GiB runner.

The timings from the same run: the cluster was ready after 45 seconds (step
6), the control plane image pull took 11 seconds (step 15), and
`kubeadm upgrade apply` took 201 seconds (step 18).

### Clean up

The script deletes the cluster when it exits, and the transcript's last line
says so. To confirm the cluster is gone, run `kind get clusters` yourself. The
lab did not capture that check, so no output is shown here.

## A dated trap table: changes that broke real upgrades

Trap table, as of 2026-12-12. The rows run newest minor first. Each row names
the change, who it hits, what to check before you upgrade, and the line that
records it. Every row except the last cites its release changelog, or the
upstream file named in it. The last row is this lab's own finding, and it is
marked as one.

| Minor | Change | Who it hits | Check before | Source |
|---|---|---|---|---|
| 1.37 | SELinuxMount graduated to GA and is on by default | Workloads with volumes on SELinux nodes | On the v1.36 cluster, read the SELinux warning events and the `selinux_warning_controller_selinux_volume_conflict` metric. Fix conflicting Pods, or set `seLinuxChangePolicy`, before the control plane moves. Not run on kind | [1.37 changelog][cl137], [SELinux blog][selinux-blog] |
| 1.37 | scheduling.k8s.io v1alpha2 dropped; promoted to v1alpha3 | Clusters holding v1alpha2 objects | "Remove all v1alpha2 objects from the kube-apiserver before performing the cluster update." | [1.37 changelog][cl137] |
| 1.37 | kubelet cAdvisor flags removed; only --housekeeping-interval stays | Nodes whose kubelet still sets a removed flag | The kubelet fails to start if any removed flag is set. Read the kubelet flags | [1.37 changelog][cl137] |
| 1.37 | kubelet eventRecordQPS of 0 now means unlimited | Kubelets whose config sets eventRecordQPS to 0 | Read eventRecordQPS in the kubelet config before the kubelet moves | [1.37 changelog][cl137] |
| 1.37 | Feature gates removed, SidecarContainers among them | Any component whose --feature-gates names a removed gate | Compare the gate list with each component's own -h output | [1.37 changelog][cl137], [feature gates][feature-gates] |
| 1.37 | kubeadm removed the v1beta3 config API | Clusters with v1beta3 kubeadm configuration | Convert it with kubeadm config migrate from a v1.35 binary | [1.37 changelog][cl137] |
| 1.37 | Served v1beta1 of ServiceCIDR, IPAddress and VolumeAttributesClass is gone | Manifests and tools that name networking.k8s.io/v1beta1 or storage.k8s.io/v1beta1 | Read the lifecycle functions. Pluto did not flag VolumeAttributesClass v1beta1 as removed at 1.37 in this lab (step 3) | [lifecycle functions][api-lifecycle] |
| 1.36 | kube-controller-manager metric volume_operation_total_errors renamed to volume_operation_errors_total | Alerts and dashboards on the old name | Search alert rules and dashboards for the old name. Also check scheduler PreBind plugins | [1.36 changelog][cl136] |
| 1.35 | kubelet --pod-infra-container-image removed; kubeadm preflight errors on cgroups v1 | Nodes that set the flag: non-kubeadm kubelets, and kubeadm clusters that pass it in kubelet extraArgs; nodes still on cgroups v1 | Drop the flag before the kubelet upgrade: remove it from kubelet `extraArgs` before the kubelet moves. Kubeadm tries to drop it from `/var/lib/kubelet/kubeadm-flags.env` during the upgrade, so check that file afterwards. For a kubeadm cluster, the changelog's way to keep cgroups v1 is failCgroupV1: false in the kubelet-config ConfigMap | [1.35 changelog][cl135] |
| 1.34 | apiserver metric label changes; kubelet --cloud-config removed; static Pods that reference API objects are denied | Dashboards on resource_prefix, type or kind labels; nodes with --cloud-config; static Pod manifests that reference API objects | Change the dashboards to the group and resource labels. Drop --cloud-config. List the static Pod manifests that reference API objects | [1.34 changelog][cl134] |
| 1.33 | nftables kube-proxy kernel check needs a non-empty value to skip; CSI drivers must not treat IsLikelyNotMountPoint false as a mount point | kube-proxy in nftables mode; CSI driver authors | Read the kube-proxy environment on nftables nodes. Read the CSI driver's mount check | [1.33 changelog][cl133] |
| lab | SystemVerification preflight fails on kind nodes: it cannot load the kernel config module "configs" | Anyone who runs kubeadm upgrade on kind nodes | Pass --ignore-preflight-errors=SystemVerification, as step 18 does. The check becomes a warning | Lab step 18. Not upstream |

The table covers only what this chapter could source. Read the changelog of
every minor you cross, not only the rows above.

> **Before you go to 1.38** (checked 2026-12-23). This lab stops at 1.37,
> because no 1.38 kind node image exists yet. Check these before you upgrade a
> real cluster:
>
> - **Env files.** The kubelet rejects an entry with `#` straight after a
>   closing single quote, such as `KEY='value'#suffix`. Containers that use one
>   may fail to start. Add a space before a comment, or put the `#` inside the
>   quotes.
> - **User namespace ID ranges.** If the `kubelet` user's range in
>   `/etc/subuid` or `/etc/subgid` ends at or past 4294967295, the kubelet
>   refuses to start. Reduce the count, and drain the node or delete Pods stuck
>   in `ContainerCreating` as the changelog describes.
> - **OIDC signing keys.** RSA keys larger than 4096 bits are rejected, so an
>   issuer that uses one stops authenticating.
> - **Removed feature gates.** Gates such as `NodeSwap`, `KubeletTracing` and
>   `DynamicResourceAllocation` no longer exist. Take them out of
>   `--feature-gates` and component config files. The features stay.
> - **Swap.** Pods with Pod-level resources can lose swap on LimitedSwap nodes.
>   See [19.01](01-kubelet-configuration-and-eviction.md#pod-level-resource-managers-beta-in-137-off-by-default).
>
> Sources: the
> [1.38 changelog](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md),
> its ACTION REQUIRED entries, and the
> [1.38 release post](https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/).
> None of this was run here.

## How it works under the hood

**What `kubeadm upgrade apply` does.** The How it works section of the
[kubeadm upgrade page][kubeadm-how] lists the work in order. It checks that
the cluster can be upgraded, enforces the skew rule, makes sure the images are
available, and upgrades the control plane or rolls it back. Then it applies
the CoreDNS and kube-proxy manifests and renews the certificates that kubeadm
manages. Step 18 shows that order in the lab's output: etcd, the API server,
the controller manager and the scheduler, each as a new static Pod manifest
that the kubelet picks up, then the kubelet configuration, the bootstrap RBAC
and the addons. The lab wraps the command in `docker exec` because the node is
a container. On a real node you run the same kubeadm command on the host.

kubeadm does not restart a static Pod by hand. It moves the new manifest into
`/etc/kubernetes/manifests` and backs up the old one, and the kubelet sees the
file change and recreates the Pod with the new spec. The line "Waiting for the
kubelet to restart the component" in the output is that handoff.

**Why a hand edit is lost.** kubeadm does not patch the static Pod manifests
in place. It reads the `kubeadm-config` ConfigMap (the first line of the apply
output), renders new manifests from it, and moves them into place. A flag that
someone added by hand to `/etc/kubernetes/manifests/kube-apiserver.yaml` is
not in the ConfigMap. The lab showed this twice. `kubeadm upgrade diff` listed
the flag as a removal, and the file no longer held it after `kubeadm upgrade
apply` (steps 17b, 17c and 18b). The lab also found that the `runtimeConfig`
key from its kind config ends up as an apiServer extra-args entry in the
ConfigMap. Removing that entry there is what removed `--runtime-config` from
the new manifest. The fix for a real cluster is the same: change the
ConfigMap, or pass a patch, and do not edit the file. The
[kubeadm reconfigure page][kubeadm-reconfigure] covers the supported routes.

**Certificates and what reloads live.** The lab saw the renewed apiserver and
etcd certificates on the wire with no restart (step 12). The source explains
why. The apiserver builds its serving certificate with
`NewDynamicServingContentFromFiles`, and that content watches the certificate
and key files with fsnotify and reloads the pair when they change
([serving options][serving-opts], [dynamic serving content][dyn-serving]). The
etcd server does not watch. The `baseConfig` function in its transport package
sets a `GetCertificate` callback that loads the files on each TLS handshake,
and a comment above it says the reload happens only when a client request
arrives and that server-side refresh by inotify or SIGHUP is a TODO
([etcd transport listener][etcd-listener]). Both the v3.6.8 source, which the
cluster ran before the upgrade, and the v3.7.0 source, which it runs after,
carry the same lines. That is why a renewed etcd certificate is served without
a restart, but the lab read the source for these two components only.

What does not reload is the client side. The kubeadm certificates page says
dynamic certificate reload is not supported for all components, and its advice
is to restart the control plane Pods after a renewal. The lab did not observe
a controller manager or scheduler reload, so it cannot confirm it either way
([kubeadm certs][kubeadm-certs-auto]). The kubelet is a separate case. It
rotates its own client certificate under `/var/lib/kubelet/pki`, and
kubelet.conf points at the `kubelet-client-current.pem` file that rotation
keeps current ([kubeadm certs][kubeadm-certs]). The apply did not touch that
certificate, and step 19 shows the serial unchanged.

**API lifecycle.** Each API type carries generated functions in
`zz_generated.prerelease-lifecycle.go`, named `APILifecycleIntroduced`,
`APILifecycleDeprecated` and `APILifecycleRemoved`. For
`networking.k8s.io/v1beta1` ServiceCIDR, the v1.37.4 file returns 1.34 for
deprecated and 1.37 for removed ([lifecycle functions][api-lifecycle]). The
apiserver's `WarningMessage` builds the text from those values. It writes "is
deprecated in v1.34+" and, when a removal release exists, ", unavailable in
v1.37+" ([deprecation.go][dep-go]). Step 13 printed that warning from kubectl,
and printed `removed_release="1.37"` for the two v1beta1 types in the
[metric][metrics]. Step 18b showed both versions gone from `kubectl
api-versions` after the upgrade. The [deprecation policy][dep] sets the rule
behind the dates.

**Gate lifecycle.** A feature gate moves through Alpha, Beta, GA and
Deprecated, and then it is removed. The stage is in the
`kubernetes_feature_enabled` metric, and the stage label is empty for GA. The
stage does not decide the default: a Beta gate can default to off ([feature
gates][feature-gates]). Step 13 counted the gates on v1.36.4 by stage, and
every one of the 76 GA gates was on. Step 20 counted them again on v1.37.4, and
25 gates had left the metric. SELinuxMount went from Beta and off to GA and
on, and SidecarContainers was gone. Both are rows in the trap table above.

**Why the skew rule is shaped as it is.** The rule follows from the upgrade
order. The apiserver moves first, so every other component must work with a
newer apiserver. The controller manager, scheduler and cloud controller
manager may trail it by one minor. The kubelets and kube-proxy move last, so
they may trail by up to three minors. The kubelet may not be newer than the
apiserver ([skew policy][skew], [upgrade order][skew-order]). The kubeadm page
adds its own limit: a kubeadm binary refuses a target one minor above itself.
Step 16b showed that refusal with v1.38.0. The skew page does not cover
kubeadm, so that rule comes from the kubeadm page and the tool.

**The emulated version.** Since v1.32 the control plane components can run
with a version set by `--emulated-version`, and the value must be no higher
than the binary's own version ([compatibility version][compat]). The flag lets
a newer binary keep the behaviour of an older minor for a while, which
separates swapping the binary from changing behaviour. The lab did not use
it, and the compatibility page lists what it changes before you set it.

## Production notes

> **In production:** upgrade one control plane node at a time. Kubeadm
> upgrades the addons only after every control plane instance is done. On an
> HA cluster the addons are applied by whichever control plane node finishes
> last (`apply` or `upgrade node`), not by the first one. Since v1.28, kubeadm
> checks whether all control plane instances are upgraded before it upgrades
> CoreDNS and kube-proxy ([kubeadm upgrade][kubeadm-how]).

> **In production:** take an etcd snapshot before the first node, and keep
> it off the node. The lab's step 10 takes one before any change. Chapter
> [19.06][c1906] covers snapshots and restore in full. A snapshot on the node
> that fails with it is no backup.

> **In production:** get to the latest patch of your current minor before
> you start the minor upgrade. The kubeadm page recommends moving to the
> latest patch promptly, and the skew policy sets the order: the most recent
> patch of the current minor first, then the most recent patch of the target
> minor ([upgrade order][skew-order]). The lab starts from v1.36.4 on purpose,
> although v1.36.8 existed, and its plan offered both beside v1.37.4 (step 16).
> Take the patch as its own change, so a failure has one cause.

> **In production:** never let kubelets sit three minors behind. A cluster
> whose kubelets are three minors behind must upgrade them before the
> control plane can move ([upgrade order][skew-order]). The kubelets are the
> last step of every upgrade, so a fleet that lags there blocks the next
> control plane upgrade.

> **In production:** drain with spare capacity. The lab's one worker was the
> only place the app could run, so draining it left the app nowhere to go
> (step 23b). A production drain needs room to move Pods somewhere else.
> Follow the safe drain guidance ([safely drain a node][safe-drain]).

> **In production:** keep kubectl and CI images on the same minor as the
> control plane, or within one minor of it. The lab's client was v1.37.2
> against a v1.37.4 server, which the skew rule allows. Pin the image tag in
> CI for the same reason.

> **In production:** upgrade at least yearly. Kubeadm's client certificates
> last one year. The apply renews them, so an upgrade cadence shorter than a
> year keeps the control plane certificates from reaching calendar expiry. A
> cluster that waits past that date has to renew by hand, with the drills in
> chapter [19.05](05-control-plane-failure-drills.md). Upgrade often enough to
> stay inside the supported minors, which ship about every four months and
> cannot be skipped, and treat the certificate renewal as a side effect, not
> the schedule.

> **In production:** alert on `apiserver_requested_deprecated_apis`. It is a
> gauge, set to 1 when a request reaches a deprecated API, with the labels
> group, version, resource, subresource and removed_release
> ([metrics][metrics]). A series with a removed_release of the next minor
> means a client still calls an API that the upgrade drops. The gauge stays
> at 1 until the apiserver restarts, so it cannot show that a client was
> fixed: use `apiserver_request_total` rates for live traffic, and the audit
> annotation `k8s.io/removed-release` to name the user and client
> ([08.01][c0801]). Diff
> `kubernetes_feature_enabled` between staging and production before you
> promote a minor, so a gate change shows up in staging first.

> **In production:** managed control planes do the control plane step for
> you. The EKS chapter, [14.02][c1402], covers that cloud's upgrade path. The
> steps in this chapter are what you run on self-managed nodes.

> **In production:** Cluster API turns this into an edit to a versioned
> object. Chapter [19.08][c1908] covers that model.

> **In production:** the `unsafe-no-fsync` etcd setting belongs to a lab
> cluster. It turns off the fsync calls that make etcd's writes durable
> across a crash. It never leaves a throwaway cluster, not even a staging
> one. Chapter
> [11.08](../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md)
> covers etcd membership in a production HA control plane.

> **In production:** on real nodes, install kubeadm, kubelet and kubectl from
> the OS package repository and pin them with `apt-mark hold` (or the dnf
> equivalent). The upgrade doc unholds only the packages that are moving and
> holds them again afterwards ([upgrading Linux nodes][upgrading-nodes]). The
> lab copied binaries with `docker cp` instead and did not run this path, so
> it is listed under "Cited, not run".


## Cited, not run

The lab ran the one-minor upgrade of a one-control-plane kind cluster. The
list below is what it did not run, with the source for each item. Each one is
described from its source, not from a run.

- **The OS package path.** `apt` or `dnf` version pins, `apt-mark hold`, and a
  node reboot, which kind nodes cannot show because they are containers. The
  lab copied binaries with `docker cp` instead. Source: [upgrading Linux
  nodes][upgrading-nodes] and the [kubeadm upgrade page][kubeadm-upgrade].
- **A multi-control-plane upgrade and a real HA join.** The lab ran `kubeadm
  init phase upload-certs --upload-certs` and read the Secret, but it never
  ran `kubeadm join --control-plane --certificate-key` or `kubeadm upgrade
  node` on a second control plane node. Stacked etcd, a load balancer behind
  `--control-plane-endpoint` and three or more control plane nodes are in the
  [high availability page][ha-kubeadm], and the topology and quorum work is
  [11.08][c1108]. The PKI read-through in step 25 is the part the lab covers.
  The JoinConfiguration patch for a kind node is in [09.01][c0901].
- **Renewal by hand and the opt-out.** `kubeadm certs renew all` and the
  static Pod restart that follows it, `--certificate-renewal=false`, and
  `kubeadm kubeconfig user`. Source: [automatic renewal][kubeadm-certs-auto],
  [upgrade reference][kubeadm-upgrade-ref], [kubeconfig users][kc-user].
- **A rollback.** The lab listed the `kubeadm-backup-etcd-*` and
  `kubeadm-backup-manifests-*` directories under `/etc/kubernetes/tmp` after
  the apply, and never restored from them or forced a failed apply. Source:
  [recovering from a failure state][kubeadm-recover].
- **A leftover `--runtime-config` or `--feature-gates` entry for something
  removed.** The lab removed the `runtime-config` entry before the upgrade, so
  it never tested what a v1.37 API server does with a stale entry. Source: the
  removed gates listed in [CHANGELOG-1.37][cl137].
- **`--emulated-version`.** The compatibility version, which separates the
  binary swap from the behaviour change. Source: [compatibility
  version][compat].
- **`SELinuxMount` on real workloads.** kind nodes have no SELinux, so the lab
  saw only the gate change from off to on. Source: [Breaking changes in
  SELinux volume labeling][selinux-blog] and [CHANGELOG-1.37][cl137].
- **Removing `scheduling.k8s.io` v1alpha2 objects before the upgrade.** The
  changelog says to remove them from the apiserver first. Source:
  [CHANGELOG-1.37][cl137].
- **Kubelet serving certificates and an external CA.** `serverTLSBootstrap`
  with CSR approval, and a cluster whose certificates an external CA signs,
  which kubeadm cannot manage. Source: the [kubelet serving
  certificates][kubeadm-certs-serving] section and the [certificate rotation
  page][cert-rotation].
- **Controller manager and scheduler certificates after `kubeadm certs
  renew`.** The docs say they are read at start. The lab observed only the
  apiserver and etcd serving certificates reload live. Source: [automatic
  certificate renewal][kubeadm-certs-auto].
- **A CNI upgrade and a kube-proxy mode change.** kindnet stayed at
  `v20260820-69b56db7` through the lab. Source: the CNI step of the [kubeadm
  upgrade page][kubeadm-upgrade] and CHANGELOG-1.37, which says kubeadm now
  sets kube-proxy mode `iptables` explicitly ([CHANGELOG-1.37][cl137]).
- **`kubeadm upgrade apply --patches`.** The flag is in [apply.go][applygo].
  The reconfiguration page covers the routes: [kubeadm
  reconfigure][kubeadm-reconfigure].
- **macOS and arm64 node binaries.** The script pins linux/arm64 SHA-256s for
  kubeadm and kubelet and darwin pins for the host tools, but the recorded run
  is linux/amd64 only.
- **A kubectl two minors behind the server.** Stated from the [skew
  policy][skew], not run (step 8).
- **`kubent -e`.** The lab ran kubent without the flag and recorded exit 0.
  That `-e` (`--exit-error`) makes it exit non-zero when it finds removed APIs
  comes from the [kubent README][kubent-gh], not from a run.
- **Release signature verification.** The lab checked SHA-256 sums and pins
  only. The cosign check is in [08.01][c0801] step 6, also not run there.
- **A run on the lab host.** The harness sent the lab to a GitHub-hosted
  runner, so the memory peak of 731 MiB comes from a 16 GiB runner.
- **kinder.** Not needed: the `docker cp` path worked, so there was no reason
  to fall back to it.

## Quick Reference

Secure forms only. The only manifest in this chapter is the lab workload in
step 9. Everything below is a command: kubeadm writes the static Pod
manifests, so the upgrade rewrites them and a hand edit does not survive it.
Run these on a control plane node, with `admin.conf` kept there.

**Pre-upgrade checks, in this order:**

1. `kubectl version` against the cluster and `kubeadm version` on the node.
   kubectl must stay within one minor of kube-apiserver.
2. `kubeadm certs check-expiration`. It covers `/etc/kubernetes/pki` and the
   certificates inside `admin.conf`, `super-admin.conf`,
   `controller-manager.conf` and `scheduler.conf`. It does not list `kubelet.conf`, because the kubelet
   rotates its client certificate under `/var/lib/kubelet/pki`.
3. An etcd snapshot before the first apply, as in [19.06][c1906], kept off the
   node.
4. Read the `removed_release` label on the
   `apiserver_requested_deprecated_apis` metric (a STABLE gauge) from
   kube-apiserver. It reflects requests this cluster actually served. The
   gauge stays at 1 until the apiserver restarts, so use the rate of
   `apiserver_request_total` for live traffic, and the audit annotation
   `k8s.io/removed-release` to find the client.
5. `pluto detect-files` against the folder of manifests. Exit codes: 2
   deprecated, 3 removed, 4 a replacement is unavailable in the target
   version (set by pluto's data, even for removed APIs). Read the rows, not
   just the code.
6. `kubent -e -f` against the same folder. Without `-e`, kubent exits 0 even
   when it finds removed APIs. Without `-f`, kubent reads the cluster and Helm
   v3 release Secrets and ConfigMaps. Use `-t` to set a target version it
   detects wrongly.
7. Back up application data. kubeadm does not touch workloads.
8. Read the target's Urgent Upgrade Notes. For 1.37 that includes SELinuxMount
   going GA, which can break workloads on SELinux nodes. Find those workloads
   on the current cluster, before the control plane moves.
9. Check each downloaded kubeadm, kubelet and kubectl against the `.sha256`
   published beside it, with `sha256sum` on Linux or `shasum -a 256` on macOS,
   and against a pin you hold. A checksum from the same host proves the
   transfer, not the origin: verify the release signature as in [08.01][c0801]
   step 6.

**Upgrade sequence:**

0. On each node, install the target kubeadm first, checked against its
   `.sha256`. An old kubeadm cannot plan the next minor.
1. First control plane node: `kubeadm upgrade plan`.
2. `kubeadm upgrade diff`, to read each static Pod manifest change first.
3. `kubeadm upgrade apply v1.37.4`. It checks the cluster is upgradeable,
   enforces skew, upgrades or rolls back, applies CoreDNS and kube-proxy when
   it is the last control plane node to upgrade (on HA, the last node applies
   them, not the first), and renews kubeadm-managed certificates.
4. Each other control plane node: `kubeadm upgrade node`. The last one to
   finish applies the addons.
5. On each control plane node, after `apply` or `upgrade node`: drain it,
   upgrade and restart the kubelet, then `kubectl uncordon <node>`.
6. Each worker, one at a time: drain with `kubectl drain <node>` (flags in
   [safely drain a node][safe-drain]), `kubeadm upgrade node`, upgrade and
   restart the kubelet, then `kubectl uncordon <node>`.

Order across the cluster: kube-apiserver on every control plane node, then the
controller manager, scheduler and cloud controller manager, then kubelets and
kube-proxy.

**Renewal:**

`kubeadm certs renew <name>` renews one certificate, and `kubeadm certs renew
all` renews every kubeadm-managed one. In an HA cluster, run it on every
control plane node. Then restart the control plane Pods, since not every
component reloads a certificate. To restart a static Pod, move its manifest
out of `/etc/kubernetes/manifests`, wait past fileCheckFrequency (20 s), and
move it back. After renewing `admin.conf`, copy it to `$HOME/.kube/config`
yourself.

**Joining control plane nodes:**

`kubeadm init --upload-certs` uploads the shared control plane certificates to
the `kubeadm-certs` Secret, encrypted with a key kubeadm prints. `kubeadm init
phase upload-certs --upload-certs` uploads them again, and `kubeadm certs
certificate-key` generates a new key. Delete the Secret as soon as the joins
finish. It expires two hours after creation, but that expiry is the backstop.

**Skew for a 1.N control plane:**

| Component | Allowed | Under 1.37 control plane |
|---|---|---|
| kube-apiserver | 1.N (HA peers within one minor) | 1.37 (1.36 mid-upgrade) |
| controller manager, scheduler, CCM | 1.N-1 to 1.N | 1.36 or 1.37 |
| kubelet | 1.N-3 to 1.N | 1.34 to 1.37 |
| kube-proxy | 1.N-3 to 1.N, near its kubelet | 1.34 to 1.37 |
| kubectl | 1.N-1 to 1.N+1 | 1.36 to 1.38 |

kubeadm adds a rule of its own: a kubeadm binary refuses a target one minor
above itself, and skipping a minor is unsupported.

**Checklist before the upgrade is done:**

- [ ] The target is one minor above the current version, never two.
- [ ] `kubeadm certs check-expiration` shows no certificate near expiry.
- [ ] An etcd snapshot exists, stored off the node.
- [ ] The metric, `pluto detect-files` and `kubent -e -f` report no removed
      API in use.
- [ ] Application data is backed up.
- [ ] The target's Urgent Upgrade Notes are read.
- [ ] Every binary matched its published SHA-256 and your pin before install,
      and its release signature was verified.
- [ ] `kubeadm upgrade diff` shows only the changes you expect.
- [ ] Every node reports the new kubelet version, and none is left cordoned.
- [ ] The `kubeadm-certs` Secret is gone, and no copy of `admin.conf` or
      `super-admin.conf` sits on a laptop or in a repository.

## Test your understanding

1. Why must the `kubeadm-certs` Secret be deleted after use, and what does it
   hold?

    <details><summary>Show answer</summary>

    It holds the CA certificates and keys (`ca.key`, `etcd-ca.key`,
    `front-proxy-ca.key`) and the service account signing key (`sa.key`, with
    `sa.pub`). A reader can sign cluster certificates or mint service account
    tokens. The Secret is encrypted with the key kubeadm prints, but whoever has
    both has everything. Its bootstrap token owner expires after two hours.
    Deleting the Secret when the joins finish shrinks that window to minutes.

    </details>

2. Why do `admin.conf` and `super-admin.conf` stay off laptops, and what is
   `kubeadm kubeconfig user` for?

    <details><summary>Show answer</summary>

    `admin.conf` is bound to `cluster-admin` (user `kubernetes-admin`, group
    `kubeadm:cluster-admins`). `super-admin.conf` carries group `system:masters`
    and bypasses RBAC, so no RBAC rule stops it. A laptop copy turns one stolen
    disk or one infected session into cluster-wide control, under an identity
    shared by everyone holding the file. Keep both on the control plane node.
    For people and tools, `kubeadm kubeconfig user` makes a kubeconfig with only
    the permissions that user needs.

    </details>

3. Why verify the SHA-256 against the published file, and what changes because
   kubent publishes none?

    <details><summary>Show answer</summary>

    The `.sha256` beside kubeadm, kubelet and kubectl is the project's statement
    of what the file should be. A cut-short download fails the comparison. This
    guide's own kubectl-convert download was truncated, and the published
    checksum caught it. A checksum fetched from the same host as the file proves
    the transfer was intact, not where the file came from: a mirror or proxy
    that serves both the file and its checksum passes. The pin the script
    carries catches a later change. Origin is the job of the release signature
    ([08.01][c0801] step 6, [05.06][c0506]). kubent publishes no checksum file
    and the
    GitHub API reports no asset digest. The pin in the lab script is a digest
    this guide computed from one download. It proves the bytes have not changed
    since then, not that the first download was upstream. For kubent, check the
    source or build it yourself before trusting the pin.

    </details>

4. Order the components of a 1.36 to 1.37 upgrade. Why can `apply` not take
   the cluster from 1.36 to 1.38?

    <details><summary>Show answer</summary>

    First control plane node: `plan`, then `apply` to v1.37.x. Then the other
    control plane nodes with `kubeadm upgrade node`. Then each worker, one at a
    time: drain, `kubeadm upgrade node`, kubelet, uncordon. Within the control
    plane, kube-apiserver goes first, then the controller manager, scheduler and
    cloud controller manager. `apply` cannot cross two minors. The lab printed
    `Specified version to upgrade to "v1.38.0" is at least one minor release
    higher than the kubeadm minor release (38 > 37). Such an upgrade is not
    supported`. The route is two steps: 1.36 to 1.37, then 1.37 to 1.38 with a
    1.38 kubeadm.

    </details>

5. A worker runs a v1.34 kubelet under a v1.37 kube-apiserver. Is that allowed,
   and what must happen before the control plane moves to 1.38?

    <details><summary>Show answer</summary>

    Yes, for now. A kubelet may be up to three minors older than the apiserver,
    and 1.34 is three minors behind 1.37. Once the apiserver is 1.38, 1.34 is
    four minors behind and outside the policy. Drain that node and upgrade its
    kubelet to at least 1.35 before the control plane moves. A cluster whose
    kubelets sit three minors behind must upgrade them before the control plane
    can move.

    </details>

6. Which certificates does an upgrade not renew?

    <details><summary>Show answer</summary>

    `apply` and `node` renew kubeadm-managed certificates, unless you pass
    `--certificate-renewal=false`, which renews none. The kubelet client
    certificate under `/var/lib/kubelet/pki` is not renewed by kubeadm, because
    the kubelet rotates it itself. The lab saw its serial unchanged after the
    apply. `check-expiration` does not list `kubelet.conf` because the kubelet
    rotates that certificate itself. Certificates signed by an
    external CA are not renewed either, since kubeadm cannot manage them. Run
    `kubeadm certs check-expiration` after every upgrade and check the rest
    yourself.

    </details>

7. What does the `removed_release` label tell you, and why can pluto and kubent
   lag it?

    <details><summary>Show answer</summary>

    `removed_release` on `apiserver_requested_deprecated_apis` names the release
    in which the API is removed, as the apiserver reports it, for requests it
    actually served. Pluto and kubent carry their own tables. In the lab, pluto
    5.24.7 reported `VolumeAttributesClass` v1beta1 as not removed at 1.37, and
    kubent 0.7.3 has no rule for it. The apiserver source marks that API removed
    in 1.37, and the upstream migration guide does not yet list 1.34 to 1.37
    removals. When a tool is silent, trust the apiserver metric and the source
    lifecycle, and update the tools.

    </details>

8. Why does one worker mean downtime?

    <details><summary>Show answer</summary>

    Drain evicts a node's Pods, and with one worker there is nowhere else for
    them to go. In the lab the web Pod sat in `Pending` from the drain until the
    kubelet was swapped and restarted and the node was uncordoned, about 55
    seconds. A second worker lets you drain the first and move its replicas, so
    a replicated workload keeps serving. The control plane follows the same
    logic: with one control plane node, `apply` restarts etcd, the apiserver,
    the controller manager and the scheduler on that node, so the API can be
    unavailable while each restarts. The lab did not probe the API during the
    apply, which took 201 seconds, so that gap is not measured.

    </details>

9. You added a flag to `/etc/kubernetes/manifests/kube-apiserver.yaml` by hand.
   What happens at the next upgrade?

    <details><summary>Show answer</summary>

    kubeadm regenerates the manifest from its configuration, so the hand edit
    is removed. In the lab, `kubeadm upgrade diff` showed the flag as a
    removal, and it was gone after `apply`. To keep a flag, put it in the
    kubeadm configuration, which kubeadm keeps in the `kubeadm-config`
    ConfigMap, and let the upgrade regenerate the manifest from there. The
    [kubeadm reconfigure page][kubeadm-reconfigure] covers the supported route,
    including `--patches` on `apply`.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.2: Deployment Models. It covers
  the lifecycle and upgrade posture of a production cluster. The guide's
  [reading list](../appendix/D-further-reading.md) pairs it with
  [08.01][c0801].
- Kubernetes: [Version skew policy][skew], [Upgrading kubeadm
  clusters][kubeadm-upgrade], and [Upgrading Linux nodes][upgrading-nodes].
- Kubernetes: [Certificate management with kubeadm][kubeadm-certs], [Creating
  highly available clusters with kubeadm][ha-kubeadm], and [Certificate
  rotation][cert-rotation].
- Kubernetes: [Deprecation policy][dep], [Deprecated API migration
  guide][dep-guide], [Feature gates][feature-gates], [Compatibility
  version][compat], [Metrics reference][metrics].
- Kubernetes: [CHANGELOG-1.37, Urgent Upgrade Notes][cl137].
- Tools: [pluto][pluto-gh] ([docs][pluto]) and [kube-no-trouble][kubent-gh].
- Related chapters: [08.01][c0801] (cluster lifecycle), [19.05][c1905]
  (expired client certificate drill), [19.06][c1906] (etcd snapshot and
  restore), [11.08][c1108] (HA and etcd members), and [14.02][c1402] (the 1.37
  trap list).

[api-lifecycle]: https://github.com/kubernetes/kubernetes/tree/v1.37.4/staging/src/k8s.io/api
[api-ver]: https://kubernetes.io/docs/reference/using-api/
[kep-3136]: https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/3136-beta-apis-off-by-default/README.md
[appendix-c]: ../appendix/C-yaml-and-api-conventions.md
[applygo]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/cmd/kubeadm/app/cmd/upgrade/apply.go
[c0004]: ../00-foundations/04-control-plane-deep-dive.md
[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0101]: ../01-core-workloads/01-pods.md
[c0101-baseline]: ../01-core-workloads/01-pods.md#baseline
[c0103]: ../01-core-workloads/03-resources-and-qos.md
[c0501]: ../05-security/01-authn-authz-rbac.md
[c0502]: ../05-security/02-pod-security.md
[c0506]: ../05-security/06-control-plane-and-node-hardening.md
[c0801]: ../08-day-2-operations/01-cluster-lifecycle.md
[c0901]: ../09-end-to-end-bookstore/01-bookstore-end-to-end.md
[c1108]: ../11-advanced-production-patterns/08-ha-control-plane-and-etcd.md
[c1402]: ../14-eks-in-production-a-to-z/02-eks-cluster-lifecycle.md
[c1904]: 04-node-maintenance-and-failure.md
[c1905]: 05-control-plane-failure-drills.md
[c1906]: 06-etcd-backup-restore-and-rebuild.md
[c1908]: 08-cluster-api-and-clusterclass.md
[cert-rotation]: https://kubernetes.io/docs/tasks/tls/certificate-rotation/
[cl133]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.33.md
[cl134]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.34.md
[cl135]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.35.md
[cl136]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.36.md
[cl137]: https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.37.md
[compat]: https://kubernetes.io/docs/concepts/cluster-administration/compatibility-version/
[dep]: https://kubernetes.io/docs/reference/using-api/deprecation-policy/
[dep-go]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/staging/src/k8s.io/apiserver/pkg/endpoints/deprecation/deprecation.go
[dep-guide]: https://kubernetes.io/docs/reference/using-api/deprecation-guide/
[dl-kubeadm]: https://dl.k8s.io/release/v1.37.4/bin/linux/amd64/kubeadm.sha256
[dl-kubelet]: https://dl.k8s.io/release/v1.37.4/bin/linux/amd64/kubelet.sha256
[dyn-serving]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/staging/src/k8s.io/apiserver/pkg/server/dynamiccertificates/dynamic_serving_content.go
[etcd-listener]: https://github.com/etcd-io/etcd/blob/v3.7.0/client/pkg/transport/listener.go
[feature-gates]: https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/
[ha-kubeadm]: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/high-availability/
[kc-user]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#kubeconfig-additional-users
[kconv-sha]: https://dl.k8s.io/release/v1.37.2/bin/linux/amd64/kubectl-convert.sha256
[kctl-sha]: https://dl.k8s.io/release/v1.37.2/bin/linux/amd64/kubectl.sha256
[kind-release]: https://github.com/kubernetes-sigs/kind/releases/tag/v0.33.0
[kubeadm-certs]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/
[kubeadm-certs-auto]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#automatic-certificate-renewal
[kubeadm-certs-ca]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#certificate-authority-rotation
[kubeadm-certs-check]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#check-certificate-expiration
[kubeadm-certs-copy]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#admin-certificate-copy
[kubeadm-certs-manual]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#manual-certificate-renewal
[kubeadm-certs-serving]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#kubelet-serving-certs
[kubeadm-constants]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/cmd/kubeadm/app/constants/constants.go
[kubeadm-how]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/#how-it-works
[kubeadm-reconfigure]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-reconfigure/
[kubeadm-recover]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/#recovering-from-a-failure-state
[kubeadm-upgrade]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/
[kubeadm-upgrade-ref]: https://kubernetes.io/docs/reference/setup-tools/kubeadm/kubeadm-upgrade/
[kubent-gh]: https://github.com/doitintl/kube-no-trouble
[kubent-rel]: https://github.com/doitintl/kube-no-trouble/releases/tag/0.7.3
[lab-evidence]: ../examples/security-lab/evidence/19-07.txt
[lab-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48952070775
[lab-script]: ../examples/security-lab/labs/19-07.sh
[metrics]: https://kubernetes.io/docs/reference/instrumentation/metrics/
[pluto]: https://pluto.docs.fairwinds.com/
[pluto-exit]: https://github.com/FairwindsOps/pluto/blob/v5.24.7/pkg/api/output.go
[pluto-gh]: https://github.com/FairwindsOps/pluto
[pluto-rel]: https://github.com/FairwindsOps/pluto/releases/tag/v5.24.7
[safe-drain]: https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
[selinux-blog]: https://kubernetes.io/blog/2026/04/22/breaking-changes-in-selinux-volume-labeling/
[serving-opts]: https://github.com/kubernetes/kubernetes/blob/v1.37.4/staging/src/k8s.io/apiserver/pkg/server/options/serving.go
[skew]: https://kubernetes.io/releases/version-skew-policy/
[skew-order]: https://kubernetes.io/releases/version-skew-policy/#supported-component-upgrade-order
[stable-txt]: https://dl.k8s.io/release/stable-1.37.txt
[upgrading-nodes]: https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/upgrading-linux-nodes/
