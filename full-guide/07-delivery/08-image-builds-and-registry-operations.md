# Image builds and registry operations inside the cluster

> A build that runs in the cluster is a workload like any other. It gets the
> baseline wherever it can, it names every image by digest, and the registry it
> pushes to is shared, mutable state with controls of its own. This chapter
> runs three builders and ko as Jobs, shows the Pod Security level each needs
> and the field that decides it, and measures the cache, the registry
> operations and the cost of QEMU.

**Estimated time:** about 50 min read (an estimate from the length) · about 25
min hands-on with the script (the recorded lab step took about 11.5 minutes)

**Tier:** A, kind on your machine. Run the lab only against clusters you own.
The whole recording is from a GitHub-hosted runner. The multi-arch step runs
only on an amd64 host that is a runner or has `LAB_QEMU=1` set.

**Prerequisites:** [00.02](../00-foundations/02-containers-and-images.md):
image layers and tags · [05.02](../05-security/02-pod-security.md): the
baseline's fields and the `restricted` level ·
[05.03](../05-security/03-supply-chain.md): digests, scans and signing ·
[07.01](01-packaging-helm.md): packaging and OCI artifacts ·
[07.03](03-cicd-pipeline.md): the pipeline and the registry it runs against

**You'll know after this:**

- say why a builder is a Job, gets the baseline where it can, and must not
  mount the node's container socket
- read the admission result for a builder Job and name the fields that set the
  Pod Security level it needs
- choose among rootless BuildKit, buildah, the Kaniko fork and ko, and say what
  each one exposes
- use the registry as a build cache and read a cold build against a warm one
- copy an image with `skopeo copy --preserve-digests`, retag it without a
  pull, and say why deleting a tag does not free disk
- mirror pinned images for an offline install and show that a Deployment pulls
  them by digest

<!-- tags: containers, builds, kaniko, buildkit, buildah, ko, registry, digests, supply-chain, admission, multi-arch -->

## Why this exists

A build can run on a CI runner outside the cluster, with a Docker daemon that
the runner owns. Builds move into the cluster because the CI agents do. When
the agents run as Pods, as [07.09](09-ci-engines-jenkins-and-gitlab.md) explains, the image
build runs as a Pod too. The build then needs the same answers as any other
workload: what it may mount, which user it runs as, and where its images come
from.

The first shortcut is the one everyone reaches for. Mount the node's container
socket into the build Pod, and the build talks to the runtime directly. The
[Pod Security chapter][ch0502] refuses that path. Its threat table says it in
one row: "A mounted runtime socket starts, stops and inspects every container
on the node". A `hostPath` is refused under `restricted`, and this chapter
does not offer a way around that refusal.

Moving the build into the cluster does not make it safe by itself. A builder
is still a workload that runs untrusted steps. A Dockerfile is code. Its `RUN`
lines run as whatever user the build gives them, they can fetch anything the
network allows, and they write files that the next stage may copy. The builder
needs the baseline, and where it cannot have the baseline, it needs a
namespace of its own, a reason and an expiry.

The choice of builder matters here. Upstream Kaniko,
[GoogleContainerTools/kaniko][kaniko-upstream], is archived, and its last push
was on 2025-06-03. The fork, [chainguard-forks/kaniko][kaniko-fork], is
maintained. Its README calls itself "a supported replacement" of the archived
repository. Two chapters already name the fork: the search chapter,
[13.05][ch1305], and the developer-experience chapter, [14.16][ch1416]. This
chapter runs it next to rootless BuildKit and buildah, shows what it needs, and
says what it does and does not give you.

## Mental model

A builder is a Job. It reads a build context from a ConfigMap, pulls the base
layers the Dockerfile names, runs each step in order and pushes the result. The
ConfigMap is a lab device: it caps the context at 1 MiB, so a real build takes
a git context, which BuildKit and Kaniko both support, or fetches the source in
an init container or from an object store. The registry has three jobs at once. It is the source of the base layers, the
cache that a later build imports from, and the place each node pulls the
finished image from.

Two identifiers decide what you can trust. A digest is a hash of the content,
so it names exactly one manifest and cannot change without changing its name.
A tag is a pointer, and anyone with push access can move it to a different
digest. A Deployment that names a tag trusts whatever that tag points to on the
day the Pod starts. Most rows of the table below follow from that one
difference.

The cache is the role that is easiest to get wrong. A build exports its cache
to the registry and a later build imports it. The cache is a set of layers the
registry holds, so it follows the same digest rules and the same deletion rules
as any other image. Hands-on shows what that costs in disk.

## Threats and controls

Each row is a path that a build opens when it is set up in the usual way. The
control is the one this chapter applies, and the last column names where the
topic goes deeper.

| Threat | Control | Where it goes deeper |
|---|---|---|
| The node's container socket is mounted into a build Pod | No `hostPath`. Use a daemonless builder: rootless BuildKit, buildah or Kaniko | [05.02][ch0502], [07.03][ch0703] |
| A builder needs more than the baseline | Its own namespace at the lowest level it works at, an exceptions entry with a reason and an expiry, and for BuildKit and buildah UID 1000 with only SETUID and SETGID added. The `privileged` label opens the whole namespace, so add RBAC and an admission policy around it | [05.09][ch0509] |
| A tag moves under a deployment | Pin the image by digest in the manifest. The lab moved the tag `stable` to another digest, and the registry accepted it | [05.03][ch0503], [15.03][ch1503], [14.12][ch1412] |
| A base image or the Dockerfile frontend is fetched by tag at build time | Pin the `FROM` image, and the frontend on the `# syntax=` line, by digest. The lab's table shows only a prefix of the digest it resolved; read the full one in `kubectl logs job/bk-cold` | [Dockerfile frontend][docker-frontend] |
| The builder image is not published by the fork's maintainers | Pin the community image by digest and name who builds it. The fork publishes no images of its own | [kaniko-build][kaniko-builder] |
| A mirror drifts from the list it was built from | Copy with digests preserved, then compare each digest to the list. The lab script stops on the first mismatch | [skopeo copy][skopeo-copy] |
| Deleted images still take disk | Run garbage collection with the registry stopped or read-only. Deleting a tag or a manifest removes only a name or a reference | [registry GC][registry-gc] |

The builder image deserves a sentence more. The fork's README says that
"Binary release artifacts such as container images are not published", and it
says the old `gcr.io/kaniko-project` images "are unmaintained and no longer
updated". A manifest that still points at one of those images points at code
nobody patches. The image this chapter runs is a community build from
[kaniko-build][kaniko-builder], pinned by its index digest. The name records
who built it, and the digest records which build it is.

Kaniko needs more than the `restricted` level allows. In the lab it ran as root
with eight capabilities added, and `baseline` admitted it. Rootless BuildKit
and buildah ran with seccomp `Unconfined` and AppArmor `Unconfined`, and
Pod Security refuses both values below the `privileged` level. The rule in the
table applies to all three. Each builder goes into its own namespace, at the
lowest level it works at, and the exception is written down with a reason and
an expiry. The lab found that level for BuildKit, field by field, in step 8 and
for the Kaniko fork in steps 10 and 11. For buildah it showed only that the
Job as run, with every field `Unconfined` or added, builds at `privileged`. It
did not look for the minimum, so `privileged` is the level of the Job as run
and not a proven floor. [05.09][ch0509] covers how that record is kept and reviewed.

## Diagrams

The flow below shows one build from the context to the node. The context is a
ConfigMap, the builder is a Job with no `hostPath`, and the registry takes part
three times: as a source of base layers, as a cache, and as the place the node
pulls from by digest.

```mermaid
flowchart LR
    CM["ConfigMap: build context"] --> JOB["Builder Job, no hostPath"]
    JOB -->|"pull base layers"| REG[("Registry")]
    JOB -->|"cache export and import"| REG
    JOB -->|"push image, digest recorded"| REG
    REG -->|"pull by digest"| NODE["Node: containerd"]
```

The table below sets the three namespace levels against the three builders. It
names the fields each builder needs. The BuildKit and buildah rows describe the
rootless Jobs. "No" means admission refuses the Job's Pod, so no Pod is
created. "Yes" means it is admitted. Admission is not the same as a successful
build: in the lab, buildah as root was admitted at `baseline` and still could
not build.

```text
Namespace (level)  Builder   Fields the builder needs            Admitted
-----------------  --------  ----------------------------------  --------
restricted         Kaniko    UID 0, eight capabilities added     no
restricted         BuildKit  seccomp and AppArmor Unconfined,    no
                             SETUID and SETGID added
restricted         buildah   as BuildKit                         no
baseline           Kaniko    UID 0, eight capabilities added     yes
baseline           BuildKit  seccomp and AppArmor Unconfined     no
baseline           buildah   as BuildKit                         no
privileged         Kaniko    UID 0, eight capabilities added     yes
privileged         BuildKit  seccomp and AppArmor Unconfined,    yes
                             SETUID and SETGID added
privileged         buildah   as BuildKit                         yes
```

For buildah, "as BuildKit" means the Job as run, with the same fields set. The
lab did not search for buildah's minimum fields, so this table says what each
level admits for that Job and not the least that buildah needs.

## Hands-on with the Bookstore

**Run it with its script.** Two blocks below create the cluster and start the
scripts. The others show what
[labs/07-08.sh](../examples/security-lab/labs/07-08.sh) and
[labs/07-08-base-bump.sh](../examples/security-lab/labs/07-08-base-bump.sh)
run, so do not paste them as they stand.

The main lab is one script, [labs/07-08.sh][lab-script] (a short second one
records [the base image move](#the-base-image-moved-to-static-debian13)). The
main script starts a registry container on the kind network, makes four
namespaces, runs the three builders as Jobs, builds with ko, works the
registry with skopeo and crane, mirrors two images, and on a runner times a
multi-arch build. Run it from `full-guide/` against a kind cluster that you
built from the guide's own config:

```bash
kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml
bash examples/security-lab/labs/07-08.sh
```

The script needs Docker, `kubectl`, `jq`, `curl`, `tar` and `python3`, and Go
for the ko steps. It downloads `crane` and `ko` itself, at pinned releases. It
refuses a remote Docker engine and a kubectl context that does not start with
`kind-`, and it deletes everything it made when it exits. The registry it starts
is plain HTTP and listens on `127.0.0.1` only. Nothing here is meant for a
shared registry or a real cluster.

The script prints every command and its output, so you can compare your run
with the recorded [transcript][lab-evidence] line by line. Steps carry the
transcript's numbers. A step marked deliberate shows a control refusing work,
and the refusal is the point of the step. `size`, `gc`, `skopeo` and `get` in
the commands below are shell functions that the script defines. Their
definitions are shown where they first matter.

### Lab header

These values come from the recorded run. A different version can change what
the transcript shows.

- Tier A: one kind node, run on a GitHub-hosted runner with 4 vCPU and about
  16 GiB of memory.
- Kubernetes v1.37.0, containerd 2.3.4, kind v0.33.0, kubectl v1.37.2.
- Docker 29.4.2 on Ubuntu 26.04.1, kernel 7.0.0-1024-azure, amd64.
- crane v0.22.1, ko v0.19.2, registry 3.1.4.
- BuildKit v0.35.2, buildah v1.46.1, Kaniko fork v1.25.25 (the image is built
  by the kaniko-build organisation, not by the fork's maintainers), skopeo
  image v1.25.1.
- binfmt `qemu-v10.2.3-68`, used in the multi-arch step only.
- The recording is [run 50857089796][lab-run], attempt 1. It is the fifth run
  of the script on a runner. The lab step took 11 minutes 31 seconds.

Measured footprint, from the same run (step 22): the node container used 524.7
MiB before any build and 845.4 MiB at the end, with a highest peak of 982 MiB
during one build (buildah). The registry container used 25.27 MiB at the end,
and its data volume held 736,888 KiB.

- Steps 23a to 23e were recorded later, on 2026-12-23, by
  [07-08-base-bump.sh][bump-script] in [run 51217179926][bump-run]: Docker
  29.4.2, Trivy 0.76.1, no cluster.

- The buildah and skopeo digests in the recording no longer exist on quay.io. The
  script now pins other images of the same versions, and a run with them on
  2026-12-23 exited 0 ([run 51225767567][quay-ok]). [A pinned image can still
  disappear](#a-pinned-image-can-still-disappear) says why. That run is a check:
  the output below is still the first recording's.

The multi-arch step runs only on an amd64 host that is a runner or has
`LAB_QEMU=1` set, because it registers QEMU in the kernel of the machine that
runs Docker. On Apple silicon, `LAB_QEMU=1` still prints `skipped` and does
nothing. The step is described in its own section.

The first run, [50842104754][lab-run1], did not pass. The second left a leak
check hit. The script now handles each of these:

- buildah ran as root in the baseline namespace and failed with
  `unshare(CLONE_NEWUSER)`. containers/storage treats a root process that lacks
  `CAP_SYS_ADMIN` as rootless. buildah then re-executes itself in a new user
  namespace, and the container cannot create one.
  The rootless Job runs because its whole `securityContext` (non-root,
  `Unconfined` seccomp, escalation allowed, `SETUID` and `SETGID`) lets that
  namespace be created. Non-root alone is not enough: the `bh-r` Job of step 11
  runs as UID 1000 and fails the same way. Step 11 also runs the root case once,
  on purpose.
- Kaniko failed on `unlinkat //product_uuid`. kind mounts that file into every
  container, and Kaniko tries to delete it. A real cluster does not have it, so
  the flag `--ignore-path=/product_uuid` is a kind detail and not part of the
  builder.
- The skopeo image's entrypoint is already `skopeo`, so the container's
  arguments start with the subcommand.
- The second run's transcript carried the path `/home/build`, which the leak
  check refuses. buildah's `HOME` is now `/buildhome`, and the Job below sets
  it.

One more thing differs between the recording and the committed script. After
the final run a guard was added to the mirror step: if a mirrored digest does
not match the list, the script now stops (`mirror_bad` and a `fail` line, shown
in the mirror section). The guard does not fire when the digests match, so the
transcript stands, but the committed file is not byte for byte the file that
ran. Two image choices differ as well. `KO_BASE` in the script and the catalog
Dockerfile's final stage now name `static-debian13`, and the buildah and skopeo
images come from other tags.

### Tools, the registry and the namespaces

**Step 0.** The script downloads `crane` and `ko` and checks each archive
against a pinned SHA-256 before it unpacks anything. The pin and the project's
published `checksums.txt` must both agree with the file, or the helper removes
the download and the script stops. The commands are the script's own.

```bash
get crane "https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_x86_64.tar.gz" crane.tgz 0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0 "https://github.com/google/go-containerregistry/releases/download/v0.22.1/checksums.txt" crane
get ko "https://github.com/ko-build/ko/releases/download/v0.19.2/ko_0.19.2_Linux_x86_64.tar.gz" ko.tgz 2ef517e70f5a9cfc5479f2ad1e0a81616c1b2353f60104332a59d8a7fffdfac9 "https://github.com/ko-build/ko/releases/download/v0.19.2/checksums.txt" ko
```

<!-- gate: output -->
```text
crane: sha256 0ab7a1d6932a213a... matches the pin and the published checksums.txt
ko: sha256 2ef517e70f5a9cfc... matches the pin and the published checksums.txt
```

<!-- gate: output -->
```text
crane 0.22.1, ko 0.19.2, kubectl v1.37.2, docker 29.4.2, node v1.37.0
```

The crane pin is the one [12.20][ch1220] already uses. A changed archive stops
the script before anything is unpacked.

**Step 1.** The registry is `registry:3.1.4`, pinned by digest. It runs
read-only, as UID 65532, with every capability dropped and `no-new-privs` set.
Its storage is a named Docker volume and not a tmpfs, because the garbage
collection step later runs a second container against the same data. Delete is
enabled so that step 17 can remove tags and manifests.

```bash
docker pull -q 'registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a' >/dev/null && docker volume create p07-08-regdata >/dev/null && docker run --rm --user 0 --entrypoint chown -v p07-08-regdata:/var/lib/registry 'registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a' 65532:65532 /var/lib/registry && echo "volume ready"
docker run -d --name p07-08-registry --network kind --read-only --cap-drop ALL --security-opt no-new-privileges --user 65532:65532 -v p07-08-regdata:/var/lib/registry -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_LOG_LEVEL=info -p 127.0.0.1:5001:5000 'registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a' >/dev/null && echo "registry started"
```

<!-- gate: output -->
```text
volume ready
registry started
```

The first command sets the owner of the volume to UID 65532 before the registry
starts, so the read-only, non-root registry can write its data. The second
starts the registry with the flags that make it read-only. Its port 5001 is
published on `127.0.0.1` only, so no other machine can reach it.

The node does not reach the registry as `localhost`, because inside the node
`localhost` is the node. containerd on the node reads a `hosts.toml` file for
each registry host, and the script writes one that maps `localhost:5001` to the
registry container on the kind network. [07.03][ch0703] step 0b shows the same
file for its own registry, and [19.03][ch1903] owns the containerd side, so read
those for how the file works. Here the script prints the file and checks the
registry's flags and catalog:

```bash
docker exec bookstore-control-plane cat /etc/containerd/certs.d/localhost:5001/hosts.toml
docker inspect p07-08-registry --format 'user={{.Config.User}} readonly={{.HostConfig.ReadonlyRootfs}} caps-dropped={{.HostConfig.CapDrop}} network={{.HostConfig.NetworkMode}}'
curl -s http://127.0.0.1:5001/v2/_catalog
```

<!-- gate: output -->
```text
[host."http://p07-08-registry:5000"]
  capabilities = ["pull", "resolve"]
```

<!-- gate: output -->
```text
user=65532:65532 readonly=true caps-dropped=[ALL] network=kind
```

<!-- gate: output -->
```text
{"repositories":[]}
```

The catalog is empty, as it should be. The mapping gives the node only the
`pull` and `resolve` capabilities for this registry.

[00.07][ch0007] loads images with `kind load` and has no registry.
[07.03][ch0703] step 0b is where a registry first joins the cluster. This
chapter starts the same registry again, with a volume and delete enabled, so
the builds and the mirror have somewhere to push.

**Step 2.** This makes one namespace per level. Each namespace sets its Pod
Security labels for enforce, audit and warn to the same level, so a namespace
reports the same level in its warnings as it enforces. The fourth namespace,
`p07-08-mirror`, is `restricted` and is used later for pulls from the mirror.

```bash
kubectl create ns p07-08-restricted
kubectl label ns p07-08-restricted pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create ns p07-08-baseline
kubectl label ns p07-08-baseline pod-security.kubernetes.io/enforce=baseline pod-security.kubernetes.io/audit=baseline pod-security.kubernetes.io/warn=baseline
kubectl create ns p07-08-privileged
kubectl label ns p07-08-privileged pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged
kubectl create ns p07-08-mirror
kubectl label ns p07-08-mirror pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
```

Each namespace gets the same NetworkPolicy pair. The first denies all ingress
and all egress for every Pod. The second allows egress only to cluster DNS, and
to ports 443 and 5000 on any address. The rule for 443 and 5000 is broader than
it needs to be. A production policy would name the registry and the upstream
hosts it needs, not every address. Save the file as `netpol.yaml` and apply it
to each namespace:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-build-egress}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
    - to: [{ipBlock: {cidr: 0.0.0.0/0}}]
      ports: [{port: 443, protocol: TCP}, {port: 5000, protocol: TCP}]
```

```bash
for n in restricted baseline privileged mirror; do kubectl -n p07-08-$n apply -f netpol.yaml; done
```

<!-- gate: output -->
```text
namespace/p07-08-restricted created
namespace/p07-08-restricted labeled
namespace/p07-08-baseline created
namespace/p07-08-baseline labeled
namespace/p07-08-privileged created
namespace/p07-08-privileged labeled
namespace/p07-08-mirror created
namespace/p07-08-mirror labeled
# ...
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-build-egress created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-build-egress created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-build-egress created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-build-egress created
```

Two of these namespaces are exceptions, and each is recorded in the exceptions
registry, `security/namespace-exceptions.yaml`, as `p07-08-baseline` and
`p07-08-privileged`. The baseline namespace holds the Kaniko fork and one
deliberate buildah run as root. The privileged namespace holds rootless
BuildKit and rootless buildah. Each entry carries a reason, the chapter that
uses it and an expiry date, and [05.09][ch0509] explains how the registry
enforces them. [05.02][ch0502] defines the three levels.

Before any build, the node and the registry use this much memory. The node
container is the one that matters.

```bash
docker stats --no-stream --format 'node and registry before any build: {{.Name}} {{.MemUsage}}' bookstore-control-plane p07-08-registry
kubectl get ns -l 'kubernetes.io/metadata.name in (p07-08-restricted,p07-08-baseline,p07-08-privileged,p07-08-mirror)' -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
node and registry before any build: bookstore-control-plane 524.7MiB / 15.61GiB
node and registry before any build: p07-08-registry 10.16MiB / 15.61GiB
```

<!-- gate: output -->
```text
NAME                STATUS   AGE   ENFORCE
p07-08-baseline     Active   2s    baseline
p07-08-mirror       Active   2s    restricted
p07-08-privileged   Active   2s    privileged
p07-08-restricted   Active   2s    restricted
```

The node idles at 524.7 MiB. Each build adds to that, and the lab measures the
peak.

### What each level admits

Step 3 asks each level what it would admit, using the three builder Jobs. Read
the fields first, because each result below traces back to one of them. They
are the fields [05.02][ch0502] defines. This section says only why each
builder asks for them.

- `seccompProfile.type: Unconfined` turns the seccomp filter off. BuildKit's
  rootless guide asks for it "for allowing several syscalls such as `unshare`
  (used by runc) and `mount` (used by snapshotters, etc)". buildah's working
  Job in this lab used the same field, and buildah also asks for a user and a
  mount namespace, but the lab did not run it with a different seccomp profile,
  so it shows no more than that.
- `appArmorProfile.type: Unconfined` turns the AppArmor profile off. The same
  guide asks for it "for allowing mounting filesystems, etc." and says it is
  not needed when the host does not use AppArmor. The kind node does not run
  AppArmor, so the lab cannot show this field deciding anything. [rootless
  guide][buildkit-rootless]
- `allowPrivilegeEscalation: true` lets a setuid or file-capability helper such
  as `newuidmap` gain what it needs when it runs. The `restricted` level
  requires `false`. Step 8 shows that `false` breaks the build.
- `capabilities.add: [SETUID, SETGID]`, after `drop: [ALL]`, is the narrowest
  capability set the lab found that works. Step 8 shows that without the two
  the build fails.

The three Jobs below are the probes of step 3. Each is a complete Job, and each
is the same spec its builder runs, except that the build steps add the cache
flags of the cache section below and a different Job name. The lab's files carry
no namespace because the script applies them with `kubectl -n`. The copies
here add the namespace each builder runs in: `p07-08-privileged` for BuildKit
and buildah, `p07-08-baseline` for Kaniko. To test another level, change the
`namespace:` line, or remove it and use `kubectl -n`, and send the Job as a
server dry run. In the buildah Job the image is the one the script pins today,
not the one in the transcript.

Each Job keeps the baseline except for the fields its builder cannot give up.
Both rootless Jobs run as UID 1000 with `runAsNonRoot`, a read-only root
filesystem, every capability dropped but two, no service account token and
only `emptyDir` and `configMap` volumes. They give up `RuntimeDefault` seccomp,
the AppArmor default and `allowPrivilegeEscalation: false`. The Kaniko Job keeps
`RuntimeDefault` seccomp and `allowPrivilegeEscalation: false`. It gives up
non-root and a read-only root filesystem, and it adds eight capabilities back
after `drop: [ALL]`.

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: bk-probe, namespace: p07-08-privileged}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: Unconfined}}
      containers:
        - name: build
          image: moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585
          env: [{name: BUILDKITD_FLAGS, value: --oci-worker-no-process-sandbox}, {name: XDG_RUNTIME_DIR, value: /tmp/run}, {name: DOCKER_CONFIG, value: /tmp/.docker}]
          command: [sh, -c]
          args:
            - >-
              mkdir -p /tmp/run /tmp/ctx /home/user/.local/tmp /home/user/.local/share/buildkit && tar xzf /in/ctx.tgz -C /tmp/ctx && exec buildctl-daemonless.sh build --frontend dockerfile.v0 --local context=/tmp/ctx --local dockerfile=/tmp/ctx --output type=image,name=p07-08-registry:5000/catalog:bk-probe,push=true,registry.insecure=true
          securityContext: {allowPrivilegeEscalation: true, readOnlyRootFilesystem: true, appArmorProfile: {type: Unconfined}, capabilities: {drop: [ALL], add: [SETUID, SETGID]}}
          resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 2Gi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: in, mountPath: /in}, {name: home, mountPath: /home/user/.local}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: in, configMap: {name: ctx}}
        - {name: home, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: vartmp, emptyDir: {}}
```

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: bh-probe, namespace: p07-08-privileged}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: Unconfined}}
      containers:
        - name: build
          image: quay.io/containers/buildah:v1.46.1-immutable@sha256:96c40cc69c7aace7b48514e114be3c8438649cb25b61a00834910e753d546882
          env: [{name: BUILDAH_ISOLATION, value: chroot}, {name: STORAGE_DRIVER, value: vfs}, {name: STORAGE_OPTS, value: "overlay.mount_program="}, {name: HOME, value: /buildhome}, {name: CONTAINERS_REGISTRIES_CONF, value: /tmp/registries.conf}]
          command: [sh, -c]
          args:
            - >-
              mkdir -p /tmp/ctx && printf 'unqualified-search-registries = ["docker.io"]\nshort-name-mode = "permissive"\n' > /tmp/registries.conf && tar xzf /in/ctx.tgz -C /tmp/ctx && buildah bud -t p07-08-registry:5000/catalog:bh-probe /tmp/ctx && buildah push --tls-verify=false p07-08-registry:5000/catalog:bh-probe
          securityContext: {allowPrivilegeEscalation: true, readOnlyRootFilesystem: true, appArmorProfile: {type: Unconfined}, capabilities: {drop: [ALL], add: [SETUID, SETGID]}}
          resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 2Gi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: vartmp, mountPath: /var/tmp}, {name: run, mountPath: /run}, {name: in, mountPath: /in}, {name: home, mountPath: /buildhome}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: in, configMap: {name: ctx}}
        - {name: home, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: vartmp, emptyDir: {}}
```

```yaml
apiVersion: batch/v1
kind: Job
metadata: {name: kn-probe, namespace: p07-08-baseline}
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 900
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: build
          image: ghcr.io/kaniko-build/dist/chainguard-forks-kaniko/executor:v1.25.25@sha256:26c094ce6def5cd53714ed0be8bd2d0130288f4ab1fd9fce88fb4703ee8cf32c
          env: []
          args: [--context=tar:///in/ctx.tgz, --dockerfile=Dockerfile, --destination=p07-08-registry:5000/catalog:kn-probe, --insecure, --ignore-path=/product_uuid, --digest-file=/tmp/digest]
          securityContext: {runAsUser: 0, runAsGroup: 0, allowPrivilegeEscalation: false, capabilities: {drop: [ALL], add: [CHOWN, DAC_OVERRIDE, FOWNER, FSETID, MKNOD, SETFCAP, SETGID, SETUID]}}
          resources: {requests: {cpu: 250m, memory: 512Mi}, limits: {memory: 2Gi}}
          volumeMounts: [{name: in, mountPath: /in}, {name: tmp, mountPath: /tmp}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: in, configMap: {name: ctx}}
        - {name: home, emptyDir: {}}
        - {name: run, emptyDir: {}}
        - {name: vartmp, emptyDir: {}}
```

Some `emptyDir` volumes are not mounted by every Job. The Kaniko Job mounts
only `tmp` and `in`, so its `home`, `run` and `vartmp` volumes are unused. The
volume list is the same for all three because one function in the script
writes all three Jobs, and an unused `emptyDir` does no harm. The `ctx`
ConfigMap holds the catalog source as a tarball. The script makes it from
`examples/bookstore-platform/app/catalog` with a `.dockerignore` added, which
the cache section prints. To apply a Job by hand, make the ConfigMap in the
Job's namespace first, with the two commands the script runs:

```bash
tar -C <dir> -czf ctx.tgz .
kubectl -n <namespace> create configmap ctx --from-file=ctx.tgz=ctx.tgz
```

The Kaniko Job runs as root with an explicit UID of 0 and adds eight
capabilities. It has no `appArmorProfile`. The step 11 attempt as UID 65532
fails, as that section shows.

The matrix comes from a server dry run of each Job in each namespace. Each
namespace warns at its own level, so "refused" in the table means the dry run
named a violation of that level and "admitted" means it named none. Here is the
raw output for BuildKit. The line breaks come from the script's `fold`:

<!-- gate: output -->
```text
restricted: refused: forbidden AppArmor profile (container "build" must not set AppArmor profile
    type to "Unconfined"), allowPrivilegeEscalation != false (container "build" must set
    securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "build" must
    not include "SETGID", "SETUID" in securityContext.capabilities.add), seccompProfile (pod must not
    set securityContext.seccompProfile.type to "Unconfined")
baseline: refused: forbidden AppArmor profile (container "build" must not set AppArmor profile type
    to "Unconfined"), seccompProfile (pod must not set securityContext.seccompProfile.type to
    "Unconfined")
privileged: admitted
```

| Builder | restricted | baseline | privileged |
|---|---|---|---|
| BuildKit, rootless (UID 1000) | refused: AppArmor Unconfined, seccomp Unconfined, allowPrivilegeEscalation not false, SETUID and SETGID added | refused: AppArmor Unconfined, seccomp Unconfined | admitted |
| buildah, rootless (UID 1000) | refused: the same four reasons as BuildKit | refused: AppArmor Unconfined, seccomp Unconfined | admitted |
| Kaniko fork, root | refused: eight capabilities added, runAsNonRoot not true, runAsUser 0 | admitted | admitted |

A dry run of a Job predicts its Pod because of how Pod Security admission
treats workload resources. The Kubernetes documentation says: "enforce mode is
**not** applied to workload resources, only to the resulting pod objects",
while audit and warn modes are applied to the workload resources, so a
namespace that warns at its own level shows the reasons its Pod would hit
([Pod Security admission][pss-admission], "Workload resources and Pod
templates"). The deliberate step below checks the prediction against a real
Job.

**Deliberate step.** The script creates the BuildKit Job for real in the
`restricted` namespace. The namespace refuses the Pod, so the Job object exists
and no Pod is created. The two commands below read what happened.

```bash
kubectl -n p07-08-restricted get events --field-selector reason=FailedCreate -o jsonpath='{.items[0].message}' | cut -c1-260
kubectl -n p07-08-restricted get pods --no-headers | wc -l
```

<!-- gate: output -->
```text
Error creating: pods "bk-probe-dxqxt" is forbidden: violates PodSecurity "restricted:latest": forbidden AppArmor profile (container "build" must not set AppArmor profile type to "Unconfined"), allowPrivilegeEscalation != false (container "build" must set secur
No resources found in p07-08-restricted namespace.
0
```

The event is the Job controller's `FailedCreate` event, and it carries the same
reasons as the dry run. The `cut` shortens the message to 260 characters, which
is why the line ends mid-word. No Pod exists.

The last check is the volumes. A builder that mounts the node's container
socket would show a `hostPath` volume, and `restricted` refuses that, as
[05.02][ch0502] explains. Step 4 reads the volume types from each Job:

```bash
for b in bk bh kn; do printf '%s: ' $b; kubectl create --dry-run=client -f $b-probe.yaml -o json | jq -c '[.spec.template.spec.volumes[] | keys[] | select(. != "name")] | unique'; done
```

<!-- gate: output -->
```text
bk: ["configMap","emptyDir"]
bh: ["configMap","emptyDir"]
kn: ["configMap","emptyDir"]
```

The `--dry-run=client` form reads only the spec, so the check does not depend
on the admission result above. The three builders use the same two volume
types, and none has a `hostPath`.

### Rootless BuildKit

BuildKit is the engine behind `docker buildx`. Its rootless image runs the
build daemon and the build steps without root on the node. The Job in the
previous section builds the same Dockerfile as the other two builders, so the
three can be compared. The lab uses BuildKit v0.35.2, published 2026-12-10
([release][buildkit-release]).

The cold run is step 5. It starts from an empty cache and exports the cache to
the registry, which the cache section explains. The Job runs in the
`privileged` namespace, so admission is not the question in this step.

<!-- gate: output -->
```text
# ...
  job.batch/bk-cold created
bk-cold: succeeded in privileged, container ran 42 s, node memory peak 946 MiB
#18 pushing manifest for p07-08-registry:5000/catalog:bk-cold@sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b done
    4.4s     [stage-1 1/3] FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5
    4.3s     [build 1/6] FROM docker.io/library/golang:1.26.12-alpine@sha256:4d2cf55d
    0.0s     [build 2/6] WORKDIR /src
    0.1s     [build 3/6] COPY go.mod go.sum ./
    0.0s     [stage-1 2/3] WORKDIR /app
    5.9s     [build 4/6] RUN go mod download
    0.1s     [build 5/6] COPY . .
    18.4s    [build 6/6] RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s
    0.1s     [stage-1 3/3] COPY --from=build /out/service /app/service
digest of catalog:bk-cold = sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b
```

The container ran for 42 seconds, and the node's memory peaked at 946 MiB. The
step table shows where the time went: `go mod download` took 5.9 seconds and
`go build` took 18.4 seconds. The table's `FROM` lines show the digest
BuildKit resolved for each base image, but the script cuts each line to 72
characters, so a digest shows only as a short prefix. Read the full digest
from BuildKit's own log (`kubectl logs job/bk-cold`) when you want to copy it
into the Dockerfile. The image's digest is
`sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b`. The
three-builder comparison at the end of this part reads the same digest from
the registry.

One thing in that table is not a model to copy. The catalog Dockerfile is the
guide's own, and all three builders pull its bases by tag: `# syntax=` names
`docker/dockerfile:1`, and at the recording the `FROM` lines named
`golang:1.26.12-alpine` and `gcr.io/distroless/static-debian12:nonroot`. The
final stage has since moved to `static-debian13` ([why, and what
changed](#the-base-image-moved-to-static-debian13)), so a new run prints that
name and another digest. The table shows the digests the tags resolved to on
that day, which is evidence after the fact, not the
control. A production Dockerfile carries `@sha256:` on each `FROM` and on the
`# syntax=` line, for example
`FROM golang:1.26.12-alpine@sha256:<64 hex characters>`. The ko section pins
its distroless base by digest, so the ko and Dockerfile comparisons are not
like for like on this point.

The upstream rootless Job example ([job example][buildkit-job]) sets seccomp
and AppArmor `Unconfined`, UID and GID 1000, the flag
`--oci-worker-no-process-sandbox` and an `emptyDir` on BuildKit's data
directory. It leaves `allowPrivilegeEscalation` and the capabilities to the
runtime's defaults. The lab's Job narrows those two to the least that builds:
escalation on, every capability dropped but SETUID and SETGID. Beyond the four
fields explained above, the Job has three more settings that belong to
BuildKit:

- **`runAsUser: 1000`.** The build runs as a numbered user that is not root. The
  rootless guide asks for `user.max_user_namespaces` to be a positive number on
  the node. The same guide lists `kernel.apparmor_restrict_unprivileged_userns`
  set to 1 as a cause of `fork/exec /proc/self/exe: permission denied` on some
  hosts ([rootless guide][buildkit-rootless]). The recorded host had that
  sysctl at 1 and the builds still passed, so it is not a failure on every host.
  If you hit that error on a recent Ubuntu node, check the value first. The lab
  did not run with it at 0.
- **`--oci-worker-no-process-sandbox`.** The guide offers this flag in place of
  `systempaths=unconfined`, and says using it "is discouraged". It cannot
  terminate processes that did not exit during an `ExecOp`, so a build that
  leaves a process running can leave it behind until the Pod ends. The guide's
  next sentence is the one that matters for exposure: the flag "allows ExecOp
  containers to kill (and potentially ptrace depending on the seccomp
  configuration) an arbitrary process in the BuildKit daemon container"
  ([rootless guide][buildkit-rootless]). With seccomp `Unconfined`, as here, a
  `RUN` step can signal or trace `buildkitd`. The lab did not try it.
- **An `emptyDir` on BuildKit's data directory.** The guide says to mount one
  on `/home/user/.local/share/buildkit` to avoid a mount error. Nothing in the
  Job is a host path.

The Pod is not a privileged container. It still needs seccomp and AppArmor
turned off, and the namespace label has to allow that.

**Deliberate step.** Step 8 is the test that tells the fields apart. It builds
the same one-line Dockerfile six times, starting from the working Job. Each time
one field is put back to its restricted value. Four of the builds fail, and the
failures are the point. The namespace is `privileged`, so the results
are about the kernel and the kubelet, not about admission.

<!-- gate: output -->
```text
bk-ok: build finished
bk-seccomp: build FAILED
    [rootlesskit:parent] error: failed to start the child: fork/exec /proc/self/exe: operation not permitted
bk-apparmor-absent: build finished
bk-apparmor-default: build FAILED
    AppArmor Pod was rejected: Cannot enforce AppArmor: AppArmor is not enabled on the host  
bk-escalation: build FAILED
    [rootlesskit:parent] error: failed to setup UID/GID map: newuidmap 33 [0 1000 1 1 100000 65536] failed: newuidmap: Could not set caps
bk-caps: build FAILED
    [rootlesskit:parent] error: failed to setup UID/GID map: newuidmap 34 [0 1000 1 1 100000 65536] failed: : fork/exec /usr/bin/newuidmap: operation not permitted
```

| Field put back | Result | Lab line |
|---|---|---|
| None: the working Job | Finishes | `bk-ok: build finished` |
| `seccompProfile` RuntimeDefault | Fails | `fork/exec /proc/self/exe: operation not permitted` |
| `allowPrivilegeEscalation: false` | Fails | `newuidmap ... Could not set caps` |
| No SETUID or SETGID added | Fails | `newuidmap ... operation not permitted` |
| `appArmorProfile` field dropped | Still builds | `bk-apparmor-absent: build finished` |
| `appArmorProfile` RuntimeDefault | The kubelet rejects the Pod | `Cannot enforce AppArmor: AppArmor is not enabled on the host` |

So the lab proves that the seccomp profile, the escalation setting and the two
capabilities each stop the build when restored. It proves nothing about
AppArmor. The kind node has none, so the field decides nothing here, and the
Pod that asks for `RuntimeDefault` never starts. The AppArmor part rests on the
upstream guide, and the chapter says so.

### buildah

buildah builds images from a Dockerfile without a daemon. It reaches the same
goal as BuildKit by another route, and its security context has the same shape.
The lab uses buildah v1.46.1, published 2026-11-11 ([release][buildah-release]).

The shape is the same because of how the tool starts. containers/storage treats
a root process without `CAP_SYS_ADMIN` as rootless, and buildah's
`MaybeReexecUsingUserNamespace` then re-executes the process in a new user and
mount namespace ([unshare_linux.go][storage-unshare], [main.go at
v1.46.1][buildah-main]). So a container with no `CAP_SYS_ADMIN` needs a user
namespace even when it runs as root, and the kernel has to allow one.

The Job sets these to avoid needing `/dev/fuse`:

- `BUILDAH_ISOLATION=chroot`. buildah's rootless tutorial uses this value
  because "the default runc does not work when running rootless"
  ([tutorial][buildah-tutorial]).
- `STORAGE_DRIVER=vfs`. The vfs driver copies layers and needs no kernel
  overlay mount.
- `STORAGE_OPTS=overlay.mount_program=`, with the value left empty. This one is
  for the build context. buildah mounts an overlay over the context directory
  for every build ([build_linux.go][buildah-overlay]). With no mount program
  set, that overlay is a kernel overlay. The other choice is `fuse-overlayfs`,
  which needs the `/dev/fuse` device, and Red Hat's guide says that using it
  "requires people running the Buildah container to provide the /dev/fuse
  device" ([Red Hat guide][redhat-buildah]).
- No `/dev/fuse` volume. The Job mounts only `emptyDir` and `configMap`
  volumes.

The Dockerfile's `FROM` lines use short names such as `golang`. BuildKit
expands them to `docker.io/library/golang`, as the step table above shows.
buildah needs to be told where to look for a short name, so the Job writes a
`registries.conf` before the build starts and points
`CONTAINERS_REGISTRIES_CONF` at it.

The cold run is step 9. The container ran for 42 seconds, and the node's memory
peaked at 982 MiB, the highest of the run. Its digest differs from BuildKit's.
The comparison at the end of this part puts the digests side by side.

<!-- gate: output -->
```text
  job.batch/bh-cold created
bh-cold: succeeded in privileged, container ran 42 s, node memory peak 982 MiB
Writing manifest to image destination
digest of catalog:bh-cold = sha256:140570abe56c7dbfef7a0649571a5e1caf8b4147ffb0f2d17c4702b5431cbe8b
```

The buildah Job has the same shape as the BuildKit Job. It runs as UID 1000,
with seccomp and AppArmor `Unconfined`, escalation allowed and the two
capabilities added, and the `privileged` namespace admits it, because the
`baseline` level refuses `Unconfined` values. The restricted-field run, below, shows what the kernel does when buildah
asks for a user namespace without them.

For buildah the lab ran three Jobs: this one, which builds, the same Job with
every restricted field, which fails, and a root Job with `RuntimeDefault`
seccomp at `baseline`, which fails. It never ran rootless buildah with
`RuntimeDefault` seccomp, no AppArmor override, escalation allowed and
`SETUID` and `SETGID` added, which is the case that would show whether buildah
needs `privileged` at all. So `privileged` is the level of the Job as run. The
lab did not find buildah's minimum fields, and the claim in this chapter is
only that the Job as run builds at `privileged`.

### The Kaniko fork

Kaniko builds images from inside a container, without a Docker daemon. The
upstream project is archived: its GitHub API record shows it archived, with the
last push on 2025-06-03T14:36:10Z ([API record][kaniko-api]).

The fork is `chainguard-forks/kaniko`. Its API record is not archived, and its
latest release is v1.25.25, published 2026-11-30 ([API record][fork-api],
[latest release][fork-latest]). The README calls the fork "a supported
replacement" of the archived repository, says "No major feature work is
planned", and says Chainguard forked it "to continue upkeep with security
patches and maintenance of the project" ([README][fork-readme]). Plan for a
maintained tool that is not growing.

The fork publishes no binaries and no images. The README says "Binary release
artifacts such as container images are not published", says the images at
`gcr.io/kaniko-project` "are unmaintained and no longer updated", and tells
users to build their own images or use Chainguard's images "as customer". Under
"Other available images" it lists the kaniko-build organisation
([README, Releases][fork-releases]).

The lab does not build its own image. It runs the community image that the
`kaniko-build` organisation builds for each of the fork's releases
([builder][kaniko-builder]), pinned by the digest of its index:

```text
ghcr.io/kaniko-build/dist/chainguard-forks-kaniko/executor:v1.25.25@sha256:26c094ce6def5cd53714ed0be8bd2d0130288f4ab1fd9fce88fb4703ee8cf32c
```

That image is built by a third party, not by the fork's maintainers. Running it
means trusting that party's pipeline as well as the fork's source. The chapter
makes the trade on purpose, because the fork has no image of its own. A reader
who wants fewer parties in the chain can build the executor from the fork's
source and push it to their own registry. The lab did not do that.

Kaniko needs more privilege than the other two builders. The lab's Job runs as
root with eight capabilities added, and `baseline` admits it. `restricted`
refuses it for three reasons: the added capabilities, `runAsNonRoot` not set to
`true`, and `runAsUser: 0`.

Kaniko also needs a writable root filesystem. It deletes the root filesystem
between stages, and it skips any path on its ignore list
([`DeleteFilesystem`][kaniko-fsutil], lines 327 to 355). That is why this Job
has no `readOnlyRootFilesystem`.

The Job passes `--ignore-path=/product_uuid`. This is a kind detail, not a
Kaniko requirement. kind mounts `product_name` and `product_uuid` into the
containers it runs ([mount-product-files.sh][kind-mount]). On the first run,
without the flag, the build ended with this error:

```text
error building image: deleting file system after stage 0: unlinkat //product_uuid: device or resource busy
```

A cluster outside kind has no such mount, so the flag can be dropped there.

The cold run is step 10. Kaniko took 60 seconds, and the node's memory peaked
at 926 MiB. The warm run, with Kaniko's cache, is in the cache section below.

<!-- gate: output -->
```text
  job.batch/kn-cold created
kn-cold: succeeded in baseline, container ran 60 s, node memory peak 926 MiB
INFO[0060] Pushing image to p07-08-registry:5000/catalog:kn-cold 
INFO[0060] Pushed p07-08-registry:5000/catalog@sha256:ebcc0143639897297699545d7be16c2fd02a6ac3518a5da9dbb6bb583b35f1a6 
digest of catalog:kn-cold = sha256:ebcc0143639897297699545d7be16c2fd02a6ac3518a5da9dbb6bb583b35f1a6
```

### Every restricted field set

Admission and the kernel are separate checks. A Pod can pass admission and
still fail when the kernel refuses a call. Step 11 tests that gap on purpose.

The [Pod Security Standards][pss] define the levels. `baseline` forbids seccomp
`Unconfined` and limits the capabilities a Pod may add to a fixed list, which
includes the eight Kaniko adds. For AppArmor it accepts an unset type,
`RuntimeDefault` or `Localhost`. `restricted` adds, among other things, that
seccomp must be `RuntimeDefault` or `Localhost`, that
`allowPrivilegeEscalation` must be `false`, that capabilities must drop `ALL`,
and that `runAsNonRoot` must be `true`.

The admission matrix in the previous section shows which Job fails which level.
Audit and warn modes apply to a Job's Pod template, and enforce applies to the
Pod the Job creates. In the lab, a BuildKit Job created for real in a
`restricted` namespace stayed with no Pod, and its event said the Job violated
`PodSecurity "restricted:latest"`.

Step 11 sets every restricted field on each builder, so that each Pod is
admitted at `restricted`, and runs the three Jobs there. It adds one more case:
buildah as root in the `baseline` namespace, with `RuntimeDefault` seccomp, all
capabilities dropped and ten added back from the baseline list. The restricted
BuildKit Job, as a fragment (the rest is the Job from the previous section):

```yaml
securityContext:                 # pod level
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  fsGroup: 1000
  seccompProfile: {type: RuntimeDefault}
containers:
  - name: build
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: {drop: [ALL]}
```

The step's own header says all of these Jobs are admitted and none of the
builds can run:

<!-- gate: output -->
```text
bk-r (in restricted): FAILED
    [rootlesskit:parent] error: failed to start the child: fork/exec /proc/self/exe: operation not permitted
bh-r (in restricted): FAILED
    Error during unshare(CLONE_NEWUSER): Operation not permitted
    2026/12/21 17:29:51 ERROR parsing PID "": strconv.Atoi: parsing "": invalid syntax
kn-r (in restricted): FAILED
    Error: error resolving source context: chown /kaniko/buildcontext: operation not permitted
bh-root (in baseline): FAILED
    Error during unshare(CLONE_NEWUSER): Operation not permitted
    2026/12/21 17:29:51 ERROR parsing PID "": strconv.Atoi: parsing "": invalid syntax
```

There are four Jobs and three different failures:

- **BuildKit with every restricted field set** fails to start its child
  process, with the same message as the `bk-seccomp` row of step 8. Step 11 sets
  seccomp, escalation and the capabilities together, so the lab cannot say how
  much of the failure each one causes. Step 8 does.
- **buildah with every restricted field set** fails with
  `Error during unshare(CLONE_NEWUSER): Operation not permitted`. The kernel
  refuses the user namespace that buildah asks for. The second line is a
  follow-on message from the same run, and the chapter does not read more into
  it.
- **Kaniko as UID 65532, with every capability dropped,** fails at the start of
  its build. It cannot change the owner of `/kaniko/buildcontext`, so the build
  never starts.
- **buildah as root in the `baseline` namespace** is admitted, then fails the
  same way as the restricted buildah. Root with the baseline's allowed
  capabilities still cannot create the user namespace.

The last case is the one to remember. `baseline` admitted the Pod, and the
kernel refused the call anyway. Admission checks the spec against a level. It
does not run the build.

Docker's seccomp page describes its default profile as an allowlist, and says
the calls that create namespaces are "gated by `CAP_SYS_ADMIN`", with an
exception for the user namespace alone ([seccomp][docker-seccomp]). That page
describes Docker's profile. The containerd default profile that the Pod ran
under is derived from Docker's, and the lab did not read it. The lab shows the
error, not which flag a profile refuses, so the chapter does not claim that
the profile blocked a particular flag. It says only that the kernel refused
the call buildah made.

### One Dockerfile, three digests

Step 12 compares the three builds. The builds ran in the earlier steps, and
step 12 only reads the registry: each tag's digest, then each manifest's layer
count and total size.

```bash
crane ls localhost:5001/catalog | tr '\n' ' '; echo
for t in bk-cold bh-cold kn-cold; do printf '%s %s ' $t "$(crane digest localhost:5001/catalog:$t 2>/dev/null)"; crane manifest localhost:5001/catalog:$t 2>/dev/null | jq -c '[.layers[].size] | {layers: length, bytes: add}'; done
```

<!-- gate: output -->
```text
bh-cold bk-apparmor-absent bk-cold bk-ok bk-src bk-warm kn-cold kn-warm 
bk-cold sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b {"layers":14,"bytes":4983191}
bh-cold sha256:140570abe56c7dbfef7a0649571a5e1caf8b4147ffb0f2d17c4702b5431cbe8b {"layers":13,"bytes":5113512}
kn-cold sha256:ebcc0143639897297699545d7be16c2fd02a6ac3518a5da9dbb6bb583b35f1a6 {"layers":14,"bytes":5585858}
```

One Dockerfile and one context give three digests. The BuildKit image has 14
layers and 4,983,191 bytes, the buildah image 13 layers and 5,113,512 bytes,
and the Kaniko image 14 layers and 5,585,858 bytes. The lab shows these numbers
and nothing more. It does not say why the layer counts or the sizes differ. To
find the cause, compare the manifests with `crane manifest`. The tag list also
holds tags from other steps, such as `bk-ok` and `bk-apparmor-absent`, which
are the step 8 builds.

### What each builder exposes

The table sets the three builders side by side. It is a trade, not a ranking.
Each builder gives up something to avoid something else.

| Builder | Level | Runs as | What it exposes |
|---|---|---|---|
| Rootless BuildKit | `privileged`, because the label must allow `Unconfined` seccomp and AppArmor | UID 1000, unprivileged Pod | Seccomp and AppArmor are off for the build. Two capabilities are added. With `--oci-worker-no-process-sandbox` and seccomp `Unconfined`, a `RUN` step can kill, and may ptrace, a process in the BuildKit daemon container (per the rootless guide, not tried here). No host path in the build Pod, but the `privileged` label admits `hostPath` for any Pod in the namespace |
| buildah | `privileged`, the level of the Job as run. The lab did not look for a lower one | UID 1000, unprivileged Pod | Seccomp and AppArmor are off. The build uses a user namespace and chroot isolation. Two capabilities are added. No host path in the build Pod, but the `privileged` label admits `hostPath` for any Pod in the namespace |
| Kaniko fork | `baseline` | Root, with eight capabilities added and a writable root filesystem | A root process in the Pod, with a writable root filesystem that Kaniko must delete between stages. The only one of the three that `baseline` admits |

The first two rows need a namespace that allows the `Unconfined` values, and
the only label that allows them is `privileged`. For BuildKit, step 8 showed
that the build needs them. For buildah, the Job as run set them and built, and
the lab did not test whether a smaller set would do. That is a real exception, and
it needs a record with a reason and an expiry. [05.09][ch0509] covers how
exception entries are kept and checked. Every other namespace stays at the
default. The label has a cost beyond the build Pod, which the section "Why the
socket is worse than a rootless builder" spells out.

The Kaniko row carries a different risk. Its Pod is admitted at `baseline`, but
it runs as root with a writable root filesystem, and `restricted` exists to
refuse that combination. The chapter does not call the setup safe. It names the
trade: root with a writable filesystem on one side, and on the other an image
from a third-party builder that the fork's maintainers do not publish.

The builders are one stage of the delivery pipeline. How a build fits into that
flow, and what an image must pass before it moves on, is in [07.03][ch0703].

### The build cache in the registry

A cold build pays for every layer. A later build pays only for the layers that
changed, and only when the cache is still there. The BuildKit Job keeps its data
directory on an `emptyDir`, so a cache kept on the builder goes away with the
Pod. The fix is to export the cache to the registry, beside the image, and
import it on the next run.

BuildKit does that with two flags, which the script appends to the BuildKit
command for steps 5 to 7:

```text
--export-cache type=registry,ref=p07-08-registry:5000/cache/catalog,mode=max,registry.insecure=true
--import-cache type=registry,ref=p07-08-registry:5000/cache/catalog,registry.insecure=true
```

`--export-cache` writes the cache to a registry reference, and `--import-cache`
reads it back before the build starts. The `mode` option decides what is
exported. The BuildKit README says that `mode=min` exports only the layers of
the resulting image, and that `mode=max` exports "all the layers of all
intermediate steps" ([README at v0.35.2][buildkit-readme]). The lab uses
`mode=max`. The Go module download and the compile are intermediate steps of a
multi-stage build, not layers of the final image, so `mode=min` would not export
them. `registry.insecure=true` is there because the registry speaks plain HTTP.

The build context carries a `.dockerignore`. The script adds it to a copy of
the catalog directory:

```text
bench
*.md
*.yaml
*_test.go
Makefile
```

**A warm run after an excluded file changes.** Step 6 appends a line to
`README.md` in the context and builds again, with the cache imported from the
registry. `README.md` matches `*.md`, so the edit never reaches the build.
Every layer that depends on the context is still valid, and BuildKit marks the
steps CACHED. The output of step 6:

<!-- gate: output -->
```text
  job.batch/bk-warm created
bk-warm: succeeded in privileged, container ran 3 s, node memory peak 673 MiB
    0.0s     [stage-1 1/3] FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5
    0.0s     [build 1/6] FROM docker.io/library/golang:1.26.12-alpine@sha256:4d2cf55d
    CACHED   [build 3/6] COPY go.mod go.sum ./
    CACHED   [build 4/6] RUN go mod download
    CACHED   [build 5/6] COPY . .
    CACHED   [build 6/6] RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s
    CACHED   [stage-1 2/3] WORKDIR /app
    CACHED   [build 2/6] WORKDIR /src
    CACHED   [stage-1 3/3] COPY --from=build /out/service /app/service
same digest as the cold build: yes (sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b)
```

The container ran for 3 seconds, against 42 for the cold build. The digest is
the cold build's digest, so the warm run produced the same image. This is the
gain the cache is for.

**A source edit.** Step 7 appends a comment line to `handlers.go` and builds
again. The output:

<!-- gate: output -->
```text
  job.batch/bk-src created
bk-src: succeeded in privileged, container ran 40 s, node memory peak 944 MiB
    0.0s     [build 1/6] FROM docker.io/library/golang:1.26.12-alpine@sha256:4d2cf55d
    0.0s     [stage-1 1/3] FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5
    CACHED   [build 2/6] WORKDIR /src
    CACHED   [build 3/6] COPY go.mod go.sum ./
    12.5s    [build 4/6] RUN go mod download
    0.0s     [build 5/6] COPY . .
    17.3s    [build 6/6] RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s
    0.4s     [stage-1 2/3] WORKDIR /app
    0.1s     [stage-1 3/3] COPY --from=build /out/service /app/service
```

The Dockerfile sets `WORKDIR /src`, copies `go.mod` and `go.sum` alone, runs
`go mod download`, and only then copies the rest of the source with `COPY . .`
and runs the build. A layer is reused when its inputs have not changed. The
module files did not change, so `WORKDIR /src` and `COPY go.mod go.sum ./` are
CACHED. The source did change, so
`COPY . .` runs again, and so does the build after it, which took 17.3 seconds.

The `go mod download` step is not marked CACHED. It shows 12.5 seconds here,
against 5.9 seconds in the cold build. The lab cannot tell a rerun from a
cached layer that the fresh Pod had to pull from the registry and unpack. The
step summary prints CACHED only when BuildKit logged CACHED, and a cache hit
that downloads its layer is logged as DONE with the download time. So the 12.5
seconds may be a registry pull, and the lab does not settle it. The evidence
for the layer order that the lab does have is the CACHED `COPY go.mod go.sum`
line, and the unchanged build above, with every step CACHED. To tell the two
cases apart on your own run, read `kubectl logs job/bk-src` around
`[build 4/6]`: an import shows a layer download, and a rerun shows `go`
output. The recording did not keep that excerpt.

The whole edit took 40 seconds, against 42 for the cold build. After an edit
this small, the compile is most of the work, and the cache gains almost
nothing. The big gain is the unchanged build: 3 seconds, with every step
CACHED.

**Kaniko with a cache repository.** Kaniko reads and writes its cache with
`--cache=true` and `--cache-repo`. The script appends three more arguments to
the Job's `args` for the cold and the warm run:

```text
--cache=true, --cache-repo=p07-08-registry:5000/cache/kaniko, --insecure-registry=p07-08-registry:5000
```

The cold run is in the previous part, at 60 seconds. The warm run read its
cache from the cache repository and took 20 seconds:

<!-- gate: output -->
```text
  job.batch/kn-warm created
kn-warm: succeeded in baseline, container ran 20 s, node memory peak 877 MiB
INFO[0020] Pushing image to p07-08-registry:5000/catalog:kn-warm 
INFO[0020] Pushed p07-08-registry:5000/catalog@sha256:ef560ffbb768454bcd966900c68a8dd1fd07bdb1921b8845e800343317f53eac 
digest of catalog:kn-warm = sha256:ef560ffbb768454bcd966900c68a8dd1fd07bdb1921b8845e800343317f53eac
```

The two Kaniko digests differ, `ebcc...` cold and `ef56...` warm. The output
does not say why, so this chapter does not guess. The timings are the measure
here: 60 seconds cold, 20 warm. Unlike BuildKit's warm run, Kaniko's did not
reproduce its cold digest.

The cache lives in the registry, not on the node, and it is part of what the
registry stores. At the end of the run the registry's data volume held 736,888
KiB. That figure covers every image, cache and mirror the run pushed, and the
lab did not measure the cache alone. Deleting a tag does not free the space. A
registry garbage collection does, run with the registry stopped or read-only.
The registry section below shows both.

### ko, with no Dockerfile

ko builds a Go program into an OCI image without a Dockerfile, and it "doesn't
require `docker` to be installed" ([ko][ko-home]). It takes the base image
from its configuration, builds the binary on your machine, and sets the
entrypoint. This section builds the same catalog module that the Dockerfile
builds, on the same base the Dockerfile's final stage used at the recording.

Two settings matter. `KO_DEFAULTBASEIMAGE` sets the base. ko's default base is
a Chainguard image, so the lab points it at the Dockerfile's final stage,
pinned by digest. `KO_DOCKER_REPO` sets the repository ko pushes to. Both are in
[ko's configuration reference][ko-config]. The recorded run exported them like
this:

```bash
export KO_DOCKER_REPO=localhost:5001/catalog-ko
export KO_DEFAULTBASEIMAGE=gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
```

The script now pins `static-debian13:nonroot` at
`sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5`, the
base the Dockerfile ends on today, so a new run pushes a different digest from
the one below.

The build runs on the catalog's source directory (`$CATALOG` is that
directory in the script, and `$work` is the script's temporary directory).
Step 13 prints the Go version, then runs ko. `time` is
the shell's, and the final `cat` prints the image reference that ko wrote to a
file:

```bash
go version
```

<!-- gate: output -->
```text
go version go1.26.12 linux/amd64
```

```bash
(cd "$CATALOG" && time ko build --bare --tags ko --sbom=spdx --image-refs "$work/ko.ref" . 2>&1 | tail -4; cat "$work/ko.ref")
```

<!-- gate: output -->
```text
2026/12/21 17:30:31 pushed blob: sha256:96ed2737ae312e0bc637b40783f7c2f23416cb72ca957aa01855f1614278e64b
2026/12/21 17:30:31 localhost:5001/catalog-ko:ko: digest: sha256:3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0 size: 2779
2026/12/21 17:30:31 Published localhost:5001/catalog-ko:ko@sha256:3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0
localhost:5001/catalog-ko:ko@sha256:3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0

real    0m33.369s
user    0m49.438s
sys 0m9.012s
localhost:5001/catalog-ko:ko@sha256:3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0
```

The build took 33 seconds of real time on the runner. ko ran `go build` on the
host, so this figure includes the compile and the push. The digest it prints,
`sha256:3918e93a...`, names the image, and the reference is pinned by digest.
The lab did not compare this image with the three Dockerfile builds, so it
makes no claim about how they differ.

Step 13 then reads the image config and the tags the registry holds for the
repository:

```bash
crane ls localhost:5001/catalog-ko
crane config localhost:5001/catalog-ko:ko | jq -c '{User: .config.User, Entrypoint: .config.Entrypoint, architecture, os}'
```

<!-- gate: output -->
```text
ko
sha256-3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0.sbom
{"User":"65532","Entrypoint":["/ko-app/catalog"],"architecture":"amd64","os":"linux"}
```

The user, 65532, comes from the base image. The entrypoint is the catalog
binary, which ko sets.

**The SBOM beside the image.** ko generates an SPDX SBOM for every image by
default, and `--sbom=none` turns it off ([ko SBOMs][ko-sbom]). The command above
asks for `spdx` explicitly. In the lab the SBOM is a second tag in the same
repository, named after the image digest, `sha256-<digest>.sbom`. The ko page
names `cosign download sbom` as the way to fetch it. The lab used `crane`
instead, in step 14, and read the format from the layer's media type:

```bash
crane manifest localhost:5001/catalog-ko:sha256-3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0.sbom | jq -c '{mediaType: .layers[0].mediaType, size: .layers[0].size}'
crane blob localhost:5001/catalog-ko@$(crane manifest localhost:5001/catalog-ko:sha256-3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0.sbom | jq -r '.layers[0].digest') | jq -c '{spdxVersion, name, packages: (.packages | length)}'
```

<!-- gate: output -->
```text
{"mediaType":"text/spdx+json","size":20868}
{"spdxVersion":"SPDX-2.3","name":"sbom-sha256:3918e93ae91065d0bb433f473367010a66134c33a98247c54e52f760a9d467b0","packages":19}
```

The SBOM is a `text/spdx+json` layer of 20,868 bytes. It is SPDX-2.3 and lists
19 packages. The lab did not sign the image or the SBOM, and did not verify
either. [05.03][ch0503] and [15.03][ch1503] cover signing and provenance.

**When ko does not fit.** ko builds Go applications. Its own page says it is
best suited to images with "a single Go application without many dependencies
on the OS base image", with "no cgo, no OS package dependencies"
([ko][ko-home]).
A service that needs packages in its image, or a runtime other than Go, is a
case for a Dockerfile. The lab built only the catalog service, which is a
static Go binary.

### The base image moved to static-debian13

The catalog builds in steps 5 to 21 used `static-debian12`. A pinned or cached
base does not update itself, and here the tag stopped moving too. distroless
[removed its Debian 12 builds][distroless-drop] on 2026-09-10, and its
[README][distroless-readme] says that tags it does not list are no longer
updated. It lists Debian 13 images only. On 2026-12-23
`static-debian12:nonroot` still resolved to the digest of the recording.
Debian 12 itself is in [long term support][debian-lts], and the four fixes
below were all published after the removal. Pulling the old tag again gets
none of them. Only a change of the `FROM` line does.

Steps 23a to 23e come from [07-08-base-bump.sh][bump-script], which needs
Docker and no cluster. It builds the catalog twice from the same source, once
with the final `FROM` line put back to the old base at the recorded digest.
Run it from `full-guide/`:

```bash
bash examples/security-lab/labs/07-08-base-bump.sh
```

Step 23c scans both images with Trivy 0.76.1. `scan` is a function in the
script that runs `trivy image --scanners vuln` and prints one line per
finding:

<!-- gate: output -->
```text
p07-08-bump:old: 4 finding(s)
  DLA-4792-1 tzdata 2026b-0+deb12u1 -> 2026c-0+deb12u1 UNKNOWN
  DLA-4845-1 ca-certificates 20250419~deb12u1 -> 20250419~deb12u2 UNKNOWN
  DLA-4854-1 tzdata 2026b-0+deb12u1 -> 2026e-0+deb12u1 UNKNOWN
  DLA-4867-1 tzdata 2026b-0+deb12u1 -> 2026f-0+deb12u1 UNKNOWN
# ...
p07-08-bump:new: 0 finding(s)
```

All four have a fix and severity `UNKNOWN`, so a gate that fails only on `HIGH`
and `CRITICAL` passes the old image. The database was dated 2026-12-22.

Step 23d compares layer digests. Each image is its base's layers plus two, one
for `WORKDIR` and one for `COPY`:

<!-- gate: output -->
```text
old: 14 layers, the first 12 are the base's, 2 added by the Dockerfile
new: 15 layers, the first 13 are the base's, 2 added by the Dockerfile
base layers the two images share: 6
```

The two added layers have different digests in the two images, but they hold
the same entries (mode, owner, size and name; timestamps left out):

<!-- gate: output -->
```text
drwxr-xr-x 65532/65532 0 app/
drwxr-xr-x 65532/65532 0 app/
-rwxr-xr-x 0/0 10764450 app/service
the same entries in both images
```

The binary is byte for byte the same, and so are the user, working directory,
entrypoint and port:

<!-- gate: output -->
```text
p07-08-bump:old /app/service sha256:316a78d901d8bab2
p07-08-bump:new /app/service sha256:316a78d901d8bab2
# ...
65532:65532 /app ["/app/service"] {"8080/tcp":{}}
65532:65532 /app ["/app/service"] {"8080/tcp":{}}
```

Step 23e starts the new image with a read-only root filesystem, every
capability dropped and `no-new-privileges`, and asks `/healthz`:

<!-- gate: output -->
```text
{"status":"ok"}
PID                 UID                 GID                 COMMAND
5626                65532               65532               /app/service
catalog listening
```

These steps built with `docker build` only. The Dockerfile still names the new
base by tag: pin it by digest for production and schedule the bump.

### Multi-arch: QEMU against native

The Docker documentation on multi-platform builds names three strategies: use
emulation through QEMU, use a builder with native nodes, or cross-compile in a
multi-stage build. It says that "Emulation with QEMU can be much slower than
native builds, especially for compute-heavy tasks like compilation" ([Docker,
multi-platform builds][docker-multiplatform]).

How the kernel hands an arm64 binary to QEMU is explained in [14.09][ch1409],
in its QEMU emulation cost paragraph, and [15.02][ch1502] shows the CI setup
with `docker/setup-qemu-action`. This section does not repeat that. It shows
what the lab does and what the timings say.

**Before the installer.** Step 21 starts by listing the handlers the kernel has
registered, then runs an arm64 binary on the amd64 host. The first run fails
on purpose:

```bash
ls /proc/sys/fs/binfmt_misc/ | tr '\n' ' '; echo
docker run --rm --platform linux/arm64 busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 uname -m
```

<!-- gate: output -->
```text
llvm-20-runtime.binfmt llvm-21-runtime.binfmt llvm-22-runtime.binfmt python3.14 register status 
Unable to find image 'busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662' locally
docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662: Pulling from library/busybox
821d9dafb26d: Pulling fs layer
821d9dafb26d: Download complete
821d9dafb26d: Pull complete
f015501df97a: Download complete
Digest: sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
Status: Downloaded newer image for busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
exec /bin/uname: exec format error
```

With no arm64 handler registered, the kernel refuses the binary, and Docker
reports `exec format error`. A Kubernetes node that lacks the handler for an
image's architecture fails the same way, and [19.03][ch1903] covers that case.

**The installer.** The installer is `tonistiigi/binfmt`, pinned here to
`qemu-v10.2.3-68` and its digest. Docker's page says it installs the QEMU
binaries and registers them with `binfmt_misc`.

```bash
docker run --privileged --rm tonistiigi/binfmt:qemu-v10.2.3-68@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0 --install arm64 >/dev/null 2>&1; echo "binfmt installer exit $?"
ls /proc/sys/fs/binfmt_misc/ | tr '\n' ' '; echo
docker run --rm --platform linux/arm64 busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 uname -m
```

<!-- gate: output -->
```text
binfmt installer exit 0
llvm-20-runtime.binfmt llvm-21-runtime.binfmt llvm-22-runtime.binfmt python3.14 qemu-aarch64 register status 
aarch64
```

The listing now includes `qemu-aarch64`, and the same command prints `aarch64`.
The arm64 binary runs under emulation.

**Why this runs only on a runner.** The installer runs a privileged container
and changes the kernel of the Docker host, and the change stays until the host
reboots. The script therefore runs it only when `GITHUB_ACTIONS=true` or
`LAB_QEMU=1`, and only on an amd64 host. A GitHub-hosted runner is a throwaway
VM, so the change costs nothing there. On your own amd64 machine, set
`LAB_QEMU=1` only if you accept a kernel change that lasts until a reboot. On
Apple silicon the script prints `skipped` whatever you set. Otherwise skip the
step and read the numbers below.

**The builder and the timed build.** The script creates a `docker-container`
builder, pinned by digest, with `network=host` so that the builder can reach
`localhost:5001` on the host. The lab ran only with this builder and did not
try the default one. It then builds one platform at a time, with `--no-cache`,
and times each build with the shell's `$SECONDS`:

```bash
docker buildx create --name p07-08-multi --driver docker-container --driver-opt network=host --driver-opt image=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c --use
docker buildx inspect --bootstrap
docker buildx build --progress=plain --no-cache --platform linux/arm64 --output type=image,name=localhost:5001/catalog:arm64,push=true,registry.insecure=true "$CATALOG"
```

**The timings.** Step 21 builds the catalog Dockerfile for each platform alone,
without the cache. The amd64 build is native, and the arm64 build runs its
compiles under QEMU. The numbers from the final run:

<!-- gate: output -->
```text
linux/amd64: exit 0, 29 s wall
    3.7s     [build 1/6] FROM docker.io/library/golang:1.26.12-alpine@sha256:4d2cf55d
    1.7s     [stage-1 1/3] FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5
    1.2s     [stage-1 2/3] WORKDIR /app
    0.9s     [build 2/6] WORKDIR /src
    0.0s     [build 3/6] COPY go.mod go.sum ./
    1.8s     [build 4/6] RUN go mod download
    1.7s     [build 5/6] COPY . .
    17.2s    [build 6/6] RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s
    0.1s     [stage-1 3/3] COPY --from=build /out/service /app/service
linux/arm64: exit 0, 236 s wall
    3.3s     [build 1/6] FROM docker.io/library/golang:1.26.12-alpine@sha256:4d2cf55d
    0.8s     [stage-1 1/3] FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5
    0.6s     [stage-1 2/3] WORKDIR /app
    1.4s     [build 2/6] WORKDIR /src
    0.2s     [build 3/6] COPY go.mod go.sum ./
    10.3s    [build 4/6] RUN go mod download
    0.1s     [build 5/6] COPY . .
    219.8s   [build 6/6] RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s
    0.0s     [stage-1 3/3] COPY --from=build /out/service /app/service
```

The arm64 `go build` step took 219.8 seconds, which is 12.8 times the native
step of 17.2 seconds. The whole arm64 build took 236 seconds, 8.1 times the 29
seconds of the amd64 build. These are one runner's readings, not a benchmark.
Four earlier runs of the same script measured 313, 337, 266 and 248 seconds for arm64,
so the arm64 time moves by about a hundred seconds from run to run. Read the
ratio as the signal and the seconds as one run.

**The image index.** Building both platforms in one command pushes one tag
that points at an image index:

```bash
docker buildx build --platform linux/amd64,linux/arm64 --output type=image,name=localhost:5001/catalog:multi,push=true,registry.insecure=true "$CATALOG" 2>&1 | tail -1
docker buildx imagetools inspect localhost:5001/catalog:multi | grep -E '^(MediaType|Digest)|Platform'
```

<!-- gate: output -->
```text
#28 DONE 0.0s
MediaType: application/vnd.oci.image.index.v1+json
Digest:    sha256:8ae7309586a8d9a2e9674843bc7ee4227660441bc561a7fbcfabe11bb1c74754
  Platform:    linux/amd64
  Platform:    linux/arm64
  Platform:    unknown/unknown
  Platform:    unknown/unknown
```

The two `unknown/unknown` entries are attestation entries, which `buildx`
lists without a platform. The lab did not open them. A client that pulls
`catalog:multi` gets the image for its own platform.

**ko on both platforms.** ko cross-compiles Go for each platform on the amd64
host, so it needs no emulation:

```bash
(cd "$CATALOG" && KO_DOCKER_REPO=localhost:5001/catalog-ko ko build --bare --tags ko-multi --platform linux/amd64,linux/arm64 . 2>&1 | tail -1)
```

<!-- gate: output -->
```text
localhost:5001/catalog-ko:ko-multi@sha256:1d9e55c0aea292cc39915ef980042bb52646ce461136db15ead6a6a910118f04

ko, both platforms, cross-compiled with no emulation: 19 s wall
```

```bash
crane manifest localhost:5001/catalog-ko:ko-multi | jq -c '[.manifests[].platform | .os + "/" + .architecture]'
```

<!-- gate: output -->
```text
["linux/amd64","linux/arm64"]
```

For a Go service, ko takes the third strategy from the Docker page with no
Dockerfile at all. Both platforms took 19 seconds, against 236 seconds for the
QEMU build of arm64 alone. That comparison is not like for like. ko ran on a
host whose Go module and build cache step 13 had already warmed (33 seconds
cold, 19 seconds for two platforms), and the Docker builds used `--no-cache`,
so 19 seconds against 236 overstates the gap. The 12.8 times between the two
`go build` steps is the like-for-like figure. A multi-stage Dockerfile can cross-compile the same
way. A build that needs native code for the other architecture goes back to
QEMU, or to a native builder for that platform.

### skopeo and crane

Steps 15 to 20 work on the registry without a Docker daemon in the loop. Both
clients below read and write manifests and digests, so an image can move
between repositories without a pull onto a node.

The script runs `skopeo` from a container image on the kind network, pinned by
digest. skopeo's install guide offers distribution packages and a container
image, and does not offer a prebuilt binary ([install guide][skopeo-install]),
so the image is the pinned way to run it here. The newest tag in the image
repository is v1.25.1. skopeo v1.25.2 is released, but its image was not on
that repository when the lab was prepared ([releases][skopeo-releases]). The
script wraps the container in a shell function, so the commands below read like
a local `skopeo`:

```bash
skopeo() { docker run --rm --network kind --user 65532:65532 --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp -e HOME=/tmp "$SK_IMG" "$@"; }
```

`$SK_IMG` is the pinned image. The recording used
`quay.io/skopeo/stable:v1.25.1` at a digest that is now gone, and the script
pins this one:

```text
quay.io/containers/skopeo:v1.25.1-immutable@sha256:0df8ebc073f05514f9fb4d8a991886549d2d449f5c98597163bd0a013d5baf0d
```

The container is read-only and non-root, with every capability dropped, like
the registry. It reaches the registry by its name on the kind network.

`skopeo inspect` reads a tag's manifest and prints what it names. It copies
nothing. Here it prints the digest, the platform and the layer count:

```bash
skopeo inspect --tls-verify=false docker://p07-08-registry:5000/catalog:bk-cold | jq -c '{Digest, Architecture, Os, layers: (.Layers | length)}'
```

<!-- gate: output -->
```text
{"Digest":"sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b","Architecture":"amd64","Os":"linux","layers":14}
```

Next, `skopeo copy` moves the image to a second repository on the same
registry. `--preserve-digests` keeps the source digest on the copy, and
skopeo's manual says the flag makes the copy fail when the digest cannot be
preserved ([skopeo-copy(1)][skopeo-copy]).

```bash
skopeo copy --preserve-digests --src-tls-verify=false --dest-tls-verify=false docker://p07-08-registry:5000/catalog:bk-cold docker://p07-08-registry:5000/releases/catalog:1.0.0 2>&1 | tail -2
crane digest localhost:5001/releases/catalog:1.0.0
```

<!-- gate: output -->
```text
# ...
Writing manifest to image destination
sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b
```

<!-- gate: output -->
```text
the copy kept the digest
```

The digest that `crane digest` prints for the copy is the `sha256:f440...` that
`skopeo inspect` printed for the source, and the script compares the two and
prints `the copy kept the digest`. That digest comparison is the check the rest
of the chapter relies on.

`crane` is the second client. The lab pins v0.22.1, and [12.20][ch1220] uses
the same pin and checksum. `crane digest` prints the digest of a reference
without pulling the image, and [15.11][ch1511] shows one `crane digest` call in
a daily-operations context.

`crane tag` adds a tag to a manifest that is already in the registry. No layer
moves and nothing is pulled. The lab uses it to put `stable` on one image, then
on another, then checks that the first digest still resolves:

```bash
crane tag localhost:5001/catalog:bk-cold stable && crane digest localhost:5001/catalog:stable
crane tag localhost:5001/catalog:kn-cold stable && crane digest localhost:5001/catalog:stable
crane digest localhost:5001/catalog@sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b >/dev/null && echo "the digest sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b still resolves"
```

<!-- gate: output -->
```text
2026/12/21 17:30:38 localhost:5001/catalog:stable: digest: sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b size: 2934
sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b
2026/12/21 17:30:38 localhost:5001/catalog:stable: digest: sha256:ebcc0143639897297699545d7be16c2fd02a6ac3518a5da9dbb6bb583b35f1a6 size: 2521
sha256:ebcc0143639897297699545d7be16c2fd02a6ac3518a5da9dbb6bb583b35f1a6
the digest sha256:f440245e85b3b55540751ea2681d76b5617a7cc6de740e33300be8ef4412562b still resolves
```

The second `crane tag` moved `stable` from the digest that ends in `f440` to the
digest that ends in `ebcc`. The registry, `registry:3.1.4`, accepted the move
without a warning. A tag is a pointer, and nothing on this registry stops it
from moving. The old digest still resolves, because a digest names the bytes
and does not depend on any tag.

That is why digest pinning, which [05.03][ch0503] introduces, matters more than
a tag name. A Deployment that names `catalog:stable` follows the pointer to
whatever digest the tag names next. A Deployment that names the `f440` digest
keeps running the bytes it was reviewed with. [15.03][ch1503] covers signing
those digests, so a reviewer can check that the bytes behind a digest came from
the pipeline.

Some registries refuse a tag move. Amazon ECR has a tag immutability setting for
each repository, and [14.12][ch1412] sets it in its first step. Google's
Artifact Registry has an `--immutable-tags` setting for a Docker repository,
and with it on, pushing an image under a tag already used by another version is
not permitted ([Artifact Registry docs][ar-immutable]). The lab ran neither. It
ran `registry:3.1.4`, which lets a tag move. Read a tag as a label you can
change, and pin the digest in anything you deploy.

### Delete, then collect garbage

Deleting a tag from a registry does not shrink its disk. The registry stores
each manifest and each layer as a blob. A delete removes a name or a manifest
reference, and the blobs stay on disk until a garbage collection finds that
nothing refers to them. The lab shows the difference with the size of the data
volume before and after each step. It uses two helpers, `size` and `gc`:

```bash
size() { docker run --rm --entrypoint du -v p07-08-regdata:/var/lib/registry "$REG_IMG" -sk /var/lib/registry | cut -f1; }
gc() { docker run --rm --user 65532:65532 --read-only --cap-drop ALL -e REGISTRY_STORAGE_DELETE_ENABLED=true -e REGISTRY_LOG_LEVEL=info -v p07-08-regdata:/var/lib/registry "$REG_IMG" garbage-collect "$@" /etc/distribution/config.yml 2>&1 | grep 'blobs marked'; }
```

`size` prints the volume in KiB. `gc` runs `registry garbage-collect` against
the registry's own config, `/etc/distribution/config.yml`, in a second
container that shares the data volume, and keeps only the line that counts the
blobs. `$REG_IMG` is the same `registry:3.1.4` image by digest.

```bash
echo "registry data: $(size) KiB"
curl -s -o /dev/null -w 'DELETE the tag stable: HTTP %{http_code}\n' -X DELETE http://127.0.0.1:5001/v2/catalog/manifests/stable
crane ls localhost:5001/catalog | tr '\n' ' '; echo
echo "registry data after deleting the tag: $(size) KiB"
curl -s -o /dev/null -w 'DELETE the manifest of kn-warm: HTTP %{http_code}\n' -X DELETE http://127.0.0.1:5001/v2/catalog/manifests/sha256:ef560ffbb768454bcd966900c68a8dd1fd07bdb1921b8845e800343317f53eac
crane ls localhost:5001/catalog | tr '\n' ' '; echo
echo "registry data after deleting the manifest: $(size) KiB"
```

<!-- gate: output -->
```text
registry data: 525416 KiB
DELETE the tag stable: HTTP 202
bh-cold bk-apparmor-absent bk-cold bk-ok bk-src bk-warm kn-cold kn-warm 
registry data after deleting the tag: 525380 KiB
DELETE the manifest of kn-warm: HTTP 202
bh-cold bk-apparmor-absent bk-cold bk-ok bk-src bk-warm kn-cold 
registry data after deleting the manifest: 525348 KiB
```

Both deletes returned HTTP 202. The tag delete took 36 KiB off the volume and
the manifest delete took 32 KiB. The tag `stable` is gone from the registry's
view, and so is `kn-warm`. The blobs are still on disk, so the volume barely
moved.

The garbage collector is the part that frees space. The registry's guide says
to run it with the registry "in read-only mode or not running at all", and it
warns that an image pushed during a collection can lose its layers. It marks
every blob that a manifest still reaches and sweeps the rest. The
`--delete-untagged` option "can be used to delete manifests that are not
currently referenced by a tag" ([garbage collection guide][registry-gc]). The
lab stops the registry container first, with `docker stop`. The dry runs come
first:

```bash
gc --dry-run
gc --delete-untagged --dry-run
```

<!-- gate: output -->
```text
63 blobs marked, 4 blobs and 0 manifests eligible for deletion
58 blobs marked, 9 blobs and 2 manifests eligible for deletion
```

The dry run without `--delete-untagged` finds four blobs to delete and no
manifests. With `--delete-untagged` it also finds two manifests that no tag
names, and nine blobs. The lab did not identify those two manifests. That is
why you read the dry-run counts first: `--delete-untagged` removes any
manifest that no tag names, including the child manifests of an index and any
untagged artifact you attached later, so it is not safe on a registry that
holds untagged manifests that something still references. A dry run changes
nothing. The real run drops `--dry-run`. It took the volume from 525,348 KiB
to 478,012 KiB, which frees 47,336 KiB, and the script then starts the
registry again and lists its tags:

<!-- gate: output -->
```text
58 blobs marked, 9 blobs and 2 manifests eligible for deletion
garbage-collect --delete-untagged, registry stopped: 525348 KiB before, 478012 KiB after
tags kept: bh-cold bk-apparmor-absent bk-cold bk-ok bk-src bk-warm kn-cold 
```

The `kn-warm` tag is gone with its manifest, and the other tags are still
there. Deleting the tag `stable` and the manifest of `kn-warm` freed 68 KiB
together. The 47,336 KiB came from the collection with the registry down.

[07.01][ch0701] starts its registry read-only and non-root, which is the state
this lab's registry is in before any of this.

### Mirror for an offline install

An offline install has no route to Docker Hub. The nodes must pull what they
need from a registry on the network, and the image must be the one you
verified. Step 18 mirrors two images from a list, using the digests that the
Bookstore's raw manifests already pin. The list is `mirror.txt`, one line per
image: a name and a digest. Both images come from Docker Hub.

```bash
cat mirror.txt
```

<!-- gate: output -->
```text
busybox sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
redis sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5
```

The loop copies each image with every platform in its index and keeps the
digests. `--all` copies every manifest in an index, and not only the one for the
host's platform ([skopeo-copy(1)][skopeo-copy]). `REG_IN` is
`p07-08-registry:5000`, the registry as the skopeo container sees it. The
`:pinned` tag is a name for humans. The Deployment below uses the digest.

```bash
while read -r name dig; do skopeo copy --all --preserve-digests --dest-tls-verify=false "docker://docker.io/library/$name@$dig" "docker://$REG_IN/mirror/$name:pinned" 2>&1 | tail -1; done < mirror.txt
```

<!-- gate: output -->
```text
Storing list signatures
Storing list signatures
```

After the copy the script checks each mirrored digest against the list. A
mismatch removes the mirrored manifest and stops the script, so a mirror that
changed the bytes never reaches the Deployment step. This is the guard that was
added after the final recording. The loop, with the guard:

```bash
while read -r name dig; do
  got=$(crane digest "$REG_OUT/mirror/$name:pinned" 2>/dev/null)
  if [ "$got" = "$dig" ]; then echo "mirror/$name: digest $got matches the list"
  else echo "mirror/$name: DIGEST MISMATCH ($got), removing it"; curl -s -o /dev/null -X DELETE "http://127.0.0.1:$REG_PORT/v2/mirror/$name/manifests/$got"; echo "MIRROR CHECK FAILED for $name" >&2; mirror_bad=1; fi
done < mirror.txt
[ -z "$mirror_bad" ] || fail "a mirrored image did not match its pinned digest; stopping before it is deployed"
```

<!-- gate: output -->
```text
mirror/busybox: digest sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 matches the list
mirror/redis: digest sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5 matches the list
```

The recording shows only the two `matches the list` lines, because the digests
matched. The mismatch branch did not run in the recorded run, so the chapter has
no output for it.

Next is the workload. The Deployment runs `redis` from the mirror, by digest,
in the `restricted` namespace `p07-08-mirror`. The manifest is complete and
carries the baseline from [01.01][ch0101]. It sets
`automountServiceAccountToken: false`, runs as UID 999 with `runAsNonRoot` and
`RuntimeDefault` seccomp, sets `allowPrivilegeEscalation: false`, a read-only
root filesystem and `drop: [ALL]`, and gives the data directory an `emptyDir`.
The image is the mirror's copy, pinned by the digest from the list.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata: {name: redis, namespace: p07-08-mirror}
spec:
  replicas: 1
  selector: {matchLabels: {app: redis}}
  template:
    metadata: {labels: {app: redis}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 999, runAsGroup: 999, fsGroup: 999, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: redis
          image: localhost:5001/mirror/redis@sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5   # redis:7, mirrored
          args: [--save, "", --appendonly, "no"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 128Mi}}
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
```

Save it as `redis.yaml`, apply it, wait for the rollout, and read the image ID
the node ran:

```bash
kubectl apply -f redis.yaml
kubectl -n p07-08-mirror rollout status deploy/redis --timeout=240s
kubectl -n p07-08-mirror get pod -l app=redis -o jsonpath='{.items[0].status.containerStatuses[0].imageID}{"\n"}'
```

<!-- gate: output -->
```text
deployment.apps/redis created
Waiting for deployment "redis" rollout to finish: 0 of 1 updated replicas are available...
deployment "redis" successfully rolled out
localhost:5001/mirror/redis@sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5
```

The image ID names the mirror's address and the digest from the list. The node
ran the mirrored copy, not the one on Docker Hub.

Step 20 proves that the mirror works when the web does not. It cuts the node's
route to the web, removes the node's own copy of the mirrored image, and
checks which Pods can still start. The rule goes on the lab node only,
`bookstore-control-plane`, and nowhere else. It refuses the node's HTTP and
HTTPS traffic to anything outside the kind network, which here is
`172.18.0.0/16`. The script reads that value from `docker network inspect
kind`, and yours may differ, so take it from there:

```bash
docker exec bookstore-control-plane iptables -I OUTPUT 1 -p tcp -m multiport --dports 80,443 ! -d 172.18.0.0/16 -j REJECT && echo "rule added: the node's HTTP and HTTPS to anything outside 172.18.0.0/16 is refused"
```

<!-- gate: output -->
```text
rule added: the node's HTTP and HTTPS to anything outside 172.18.0.0/16 is refused
```

The Pod `webpull` asks Docker Hub for busybox by digest. It is the second
manifest of this step, and the script applies it with the same baseline as the
Deployment:

```yaml
apiVersion: v1
kind: Pod
metadata: {name: webpull, namespace: p07-08-mirror}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65534, runAsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: webpull
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662   # busybox, not mirrored into the node
      command: [sleep, "60"]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 16Mi}}
```

With the rule in place, the script scales the Deployment to zero, waits for its
Pod to go, removes the node's own copy of the redis image with `crictl rmi`
(script only: it looks up the image ID with `docker exec bookstore-control-plane
crictl images` and passes it to `crictl rmi`), scales back to one replica and applies `webpull.yaml`. The node's copy must go,
or the new Pod would start without any pull. The transcript records the
removal:

<!-- gate: output -->
```text
the node's own copy of the mirrored redis image removed: Deleted: localhost:5001/mirror/redis@sha256:b6b6e3dc0c0952737748e55d5d885272840c
```

Now read the two Pods. This is a deliberate step. The `redis` Pod starts again
from the mirror, and the `webpull` Pod cannot pull from Docker Hub:

```bash
kubectl -n p07-08-mirror get pods -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,WAITING:.status.containerStatuses[0].state.waiting.reason
kubectl -n p07-08-mirror get events -o json | jq -r '[.items[] | select(.reason == "Pulled" and (.involvedObject.name | startswith("redis")))] | "redis image pulls: \(length), the last: \(last | .message)"' | sed -E 's/ in [0-9.]+m?s.*//' | cut -c1-210
kubectl -n p07-08-mirror get events -o json | jq -r '[.items[] | select(.reason == "Failed" and .involvedObject.name == "webpull")] | first | .message' | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g; s/\[[0-9a-f:]+\]/<ip>/g; s/(Failed to pull image "[^"]*").*(dial tcp [^"]*)$/\1 ... \2/' | cut -c1-330
```

<!-- gate: output -->
```text
NAME                     PHASE     WAITING
redis-79fcdfd998-lchk9   Running   <none>
webpull                  Pending   ErrImagePull
redis image pulls: 2, the last: Successfully pulled image "localhost:5001/mirror/redis@sha256:b6b6e3dc0c0952737748e55d5d885272840c7e42ba41ab1d5489f693419882f5"
Failed to pull image "docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662" ... dial tcp <ip>:443: connect: connection refused
```

The `redis` Pod runs again, and its second pull came from the mirror: the event
count says `redis image pulls: 2`. The `webpull` Pod stays in `ErrImagePull`,
and its event ends with `dial tcp <ip>:443: connect: connection refused`.
While the rule holds, the mirror is the only source the node can reach, and an
image that only Docker Hub has does not start.

Remove the rule once you have read the events. The script removes it with
`iptables -D` and the same match, and prints one line:

<!-- gate: output -->
```text
rule removed
```

### A pinned image can still disappear

A digest fixes the content you get. It does not make the registry keep it. This
lab found that out: its recording of 2026-12-21 pulled buildah and skopeo by
digest, and on 2026-12-23 both digests answered 404.

The [image documentation][quay-tags] explains it. The newest version tags, such
as `v1.46.1`, are rebuilt daily to take in security updates, so the tag moves to
a new digest under the same version number. On 2026-12-23 quay.io's tag history
for `buildah/stable:v1.46.1`, the tag the lab had used, listed 11 digests since
8 December. Only the newest still answered, and the ten before it returned 404.
`skopeo/stable:v1.25.1` gave the same result.

There are two ways to keep a pin working:

- **Pin a tag that the publisher promises not to move.** The same page says that
  the `-immutable` version tags are never overwritten once pushed, and are
  removed only for an extreme security problem. The script pins those, by
  digest. The price is that the image gets no daily security updates, so
  schedule the bump.
- **Mirror what you depend on.** The copy in your own registry stays until you
  delete it. For a build that must run again in a year, this is the one that
  does not rest on somebody else's retention policy.

To test a pin, ask the registry for the manifest without pulling the image. This
prints the digest when it exists and fails when it is gone:

```bash
crane digest quay.io/containers/buildah:v1.46.1-immutable@sha256:96c40cc69c7aace7b48514e114be3c8438649cb25b61a00834910e753d546882
```

### The footprint

Step 22 is the last check of the run. It asks what the run cost in memory and
disk, and what you need free to repeat it. The first reading, before any build,
is in step 2: 524.7 MiB for the node container. The script's second line also
prints a short note when the host has no `/proc/pressure/memory`. The runner
had the file, so the note did not appear, and the line below is the command
without it.

```bash
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}' bookstore-control-plane p07-08-registry
cat /proc/pressure/memory 2>/dev/null
docker run --rm --entrypoint du -v p07-08-regdata:/var/lib/registry 'registry:3.1.4@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a' -sk /var/lib/registry
```

<!-- gate: output -->
```text
NAME                      MEM USAGE / LIMIT
bookstore-control-plane   845.4MiB / 15.61GiB
p07-08-registry           25.27MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=97680
full avg10=0.00 avg60=0.00 avg300=0.00 total=85122
736888  /var/lib/registry
largest node memory peak over a build in this run: 982 MiB
```

At the end of the run the node container held 845.4 MiB and the registry
container 25.27 MiB. The largest node memory peak over a build was 982 MiB. The
lines starting `some` and `full` are the kernel's pressure counters for the
whole runner. Their 10-second, 60-second and 300-second averages read zero at
the end, and the totals are cumulative. The registry volume held 736,888 KiB,
about 720 MiB, as `du` reports it.

Plan for about 1 GiB of free memory for the node container at its peak, and
about 720 MiB of Docker volume for the registry. The 982 MiB figure is the peak
of the whole node container during one build, not a figure for one Pod. A Pod
that is bigger or smaller moves the number, and what else runs on the node
changes it too. The lab did not measure the disk that Docker keeps for the
builder, base and kind node images. Keep an eye on `docker stats` while a build
runs.

### Cleanup

The script deletes everything it made when it exits: the four namespaces, the
registry container and its volume, the `p07-08-multi` buildx builder from the multi-arch step, the containerd
`hosts.toml` on the node and, if it is still there, the iptables rule. To check
by hand after a run, `docker ps -a --filter name=p07-08` should print nothing,
and `kubectl get ns | grep p07-08` should print nothing once the namespaces
finish terminating. If you built the cluster for this lab, `kind delete
cluster --name bookstore` removes it.

## How it works under the hood

### How a rootless builder gets its user namespace

A rootless builder runs as UID 1000 and still needs a user namespace with a
range of mapped IDs. The map is written by `newuidmap`, a helper that checks
the caller against the ranges in `/etc/subuid` ([newuidmap(1)][newuidmap]).
The error lines of step 8 show the map it was asked for:
`newuidmap 33 [0 1000 1 1 100000 65536]` is the process ID followed by two
triples. Inside ID 0 is outside ID 1000 for one ID, and inside IDs from 1 are
outside IDs from 100000 for 65,536 IDs.

Step 8 took away one thing at a time, and the two failures that name
`newuidmap` fit what the kernel documents. `allowPrivilegeEscalation: false`
sets `no_new_privs`, and with it set "the setuid and setgid bits will no longer
change the uid or gid" and "file capabilities will not add to the permitted
set" ([no_new_privs][no-new-privs]). A helper that depends on either one stops
working, and the lab's message for it is `newuidmap: Could not set caps`. With
`add: [SETUID, SETGID]` removed, the helper cannot even start:
`fork/exec /usr/bin/newuidmap: operation not permitted`. The lab shows these
two errors. It does not trace which mechanism the image's `newuidmap` uses, so
this chapter does not say whether it is a setuid bit or a file capability.

### Why `baseline` admits what the kernel refuses

Pod Security reads a spec. It does not run the build. buildah as root in the
`baseline` namespace had `RuntimeDefault` seccomp and ten capabilities added
back, which the baseline allows, and its Pod was admitted. The build then
failed with `Error during unshare(CLONE_NEWUSER): Operation not permitted`.
The cause in the tool is the one in the buildah section: a root process
without `CAP_SYS_ADMIN` counts as rootless, so buildah asks for a user
namespace, and the kernel call fails.

Docker's seccomp page describes the default profile as an allowlist and says
the namespace calls are "gated by `CAP_SYS_ADMIN`", with an exception for the
user namespace alone ([seccomp][docker-seccomp]; the containerd default
profile is derived from Docker's, and the lab did not read it). buildah asks
for a user and a mount namespace together. The lab shows the error and does
not show which flag or which layer, the seccomp profile or the capability
check, refused the call, so this chapter does not decide that. It shows that a
spec the baseline admits is not a build that runs.

### Registry storage: blobs, manifests, and what mark and sweep keeps

The registry stores every layer, image config and manifest as a blob, named by
its digest. A tag is a name that points at one manifest digest. Deleting a tag
removes the name, and deleting a manifest removes the reference to it. Neither
frees the layers, because another image may share them. The blobs stay on disk
until garbage collection runs.

Garbage collection marks every blob that a remaining manifest reaches, then
sweeps the rest. Without `--delete-untagged`, manifests that no tag names are
kept, and so are the blobs they reach. With the option they are swept too. The
lab's two dry runs show the difference: 0 manifests eligible without it, 2 with
it. The real run, with the option and the registry stopped, took the volume from
525,348 KiB to 478,012 KiB. The collection needs the registry stopped or
read-only because it reads the state of the store and then deletes. A push that
lands between the read and the delete can lose the layers it just wrote, which
is what the guide warns about.

### A manifest list against a manifest

A manifest describes one platform: its config and its layers. A manifest list,
which OCI calls an image index, names one manifest per platform. A tag usually
points at the list, and a pull picks the entry that matches the node. The
multi-platform push in the multi-arch section made an index with an amd64
entry, an arm64 entry and two attestation entries. ko's index lists only the
two platforms.

### What `--preserve-digests` guarantees

A digest is the hash of a manifest's bytes, and a copy that writes the same
bytes produces the same digest. skopeo's manual describes the flag as
"Preserve the digests during copying. Fail if the digest cannot be preserved",
which turns a silent change into an error. The guarantee covers the copy. It
says nothing about a tag that moves later, and the lab's `stable` tag showed
that.

### How the node finds localhost:5001

The builder Pods push to `p07-08-registry:5000`, the registry's name on the
kind network, and the host and the node use `localhost:5001`. The `hosts.toml`
mapping is explained once, in step 1. [07.03][ch0703] step 0b shows the same
file, and [19.03][ch1903] owns the node side.

### Why the socket is worse than a rootless builder

A builder that mounts the node's runtime socket can start, stop and inspect
every container on the node, as [05.02][ch0502] says. That includes a container
that mounts the host filesystem, so the socket is control of the node. A
rootless builder in a `privileged` namespace has no such path. The Pod is not
privileged, it runs as UID 1000 with two capabilities, and its volumes are an
`emptyDir` and a `configMap`, which step 4 checked. What the exception gives up
is Pod Security for the whole namespace, and the build Pod's seccomp and
AppArmor filters with it. The namespace label that allows it is recorded with
an expiry.

That last point is the main exposure, so read it twice. The `privileged` label
stops Pod Security from refusing anything for every Pod in
`p07-08-privileged`, not only the build Pod. Anyone who can create a Pod or a
Job in that namespace can mount the node's runtime socket with `hostPath`, run
`privileged: true` or use `hostNetwork`, which are the things this chapter
forbids. The lab did not try that, and it ran none of the controls below.
These are the controls to put around the namespace:

- Restrict who can create Pods and Jobs there with RBAC ([05.01][ch0501]).
  Give the pipeline's service account the one verb it needs, and nobody else.
- Keep nothing else in the namespace. A second workload there inherits the
  same missing guard.
- Enforce the Job's exact fields with a ValidatingAdmissionPolicy or a Kyverno
  policy: no `hostPath`, no `privileged: true`, no `hostNetwork`, UID 1000,
  and only the two added capabilities. [05.07][ch0507] builds both kinds.

## Production notes

> **In production:** use a managed registry with immutable tags and lifecycle
> rules. The lab's `registry:3.1.4` accepted a move of `stable` from one digest
> to another, and a registry with tag immutability refuses that move. See
> [14.12][ch1412].

> **In production:** give the builders a node pool of their own, and a
> namespace for each builder. Each builder namespace above `restricted` gets an
> entry in the exceptions registry with a reason and an expiry within 12 months.
> The BuildKit and buildah Jobs as run need `privileged`, and the Kaniko
> namespace runs at `baseline`. The `privileged` label admits `hostPath`,
> privileged containers and `hostNetwork` for every Pod there, so limit who can
> create Pods and Jobs with RBAC, keep nothing else in that namespace, and
> admit only the Job's exact fields with a ValidatingAdmissionPolicy or a
> Kyverno policy ([05.07][ch0507]). The lab ran all three builders on one kind
> node and did not test a dedicated pool or those controls.

> **In production:** do not run untrusted Dockerfiles in a builder that other
> tenants' builds share. The BuildKit rootless guide says the
> `--oci-worker-no-process-sandbox` flag lets a build step kill, and perhaps
> ptrace, a process in the daemon container, and the lab's builders run with
> seccomp `Unconfined`. Give each tenant its own builder Job, so one tenant's
> `RUN` step cannot reach another's build.

> **In production:** the lab's registry is plain HTTP, and the builds pass
> `--insecure` and `registry.insecure=true`. That is for a kind lab only. The
> registry's own guide says "A production-ready registry must be protected by
> TLS and should ideally use an access-control mechanism" ([deploying a
> registry][registry-deploy]). The lab ran neither.

> **In production:** mirror the base images your builds and Pods need into a
> registry you control, and pin them by digest. In step 20 of the lab, the Pod
> that pulled busybox from Docker Hub stayed in `ErrImagePull` while the
> mirrored redis started.

> **In production:** build arm64 on arm64 nodes, not under QEMU. The emulated
> arm64 build took 236 seconds, and its `go build` step took 219.8 seconds
> against 17.2 seconds natively, which is 12.8 times as long. [14.09][ch1409]
> covers the emulation cost and Graviton. ko cross-compiled both platforms in
> 19 seconds with no emulation, on a host with a warm Go cache, so do not read
> that against the 236 seconds.

> **In production:** set memory limits on every builder container. The lab's
> Jobs request 250m CPU and 512 MiB and limit memory to 2 GiB, but the lab
> measured only the node's memory peak, at most 982 MiB during a build. It did
> not measure a builder container's own peak, so its numbers cannot set a limit
> for you.

> **In production:** the Kaniko image is a third-party build, and the fork's
> README says "No major feature work is planned". Pin the image by digest, scan
> it, record the exception with an expiry, and plan for the day you move to a
> different builder.

## Cited, not run

The items below are in this chapter's scope, and the lab did not run them. Each
is tied to the page that describes it. Read the page before you rely on the
item.

- **Kaniko built from the fork's source, or Chainguard's own images.** The lab
  ran the community build of the v1.25.25 executor. The fork's README says it
  publishes no images, and tells users to build their own or use Chainguard's
  images "as customer". Source: the [fork's README][fork-releases].
- **buildah with `fuse-overlayfs` and a `/dev/fuse` device.** The lab used `vfs`
  storage and gave the Pod no `/dev/fuse`, which a Pod gets only through a
  device plugin. Red Hat's guide says that using `fuse-overlayfs` "requires
  people running the Buildah container to provide the /dev/fuse device", and
  the project's own example for the stable image runs with seccomp unconfined
  and `/dev/fuse` ([image_build][buildah-image-build]). Source: [Red Hat's
  guide][redhat-buildah].
- **buildah at `baseline` with the fields BuildKit's ablation points to.** The
  lab ran only the all-`Unconfined` buildah Job, which builds at `privileged`.
  It did not run rootless buildah with `RuntimeDefault` seccomp, no AppArmor
  override, escalation allowed and `SETUID` and `SETGID` added, so it did not
  find the fields buildah needs. Source: buildah's [rootless tutorial][buildah-tutorial],
  which runs buildah in an OpenShift Pod under the `anyuid` constraint, with
  `cap_kill`, `cap_setgid` and `cap_setuid` as the extras. That is another
  platform's setup, and it does not settle the question for Pod Security.
- **buildah's registry cache and a warm buildah run.** The lab ran only the
  cold buildah build, on `vfs` storage. `buildah build --layers --cache-from
  --cache-to` is the cache path the manual describes, and it was not run. The
  lab has no buildah build time with a cache. Source: buildah's [build manual
  page][buildah-build].
- **BuildKit with `hostUsers: false`, `procMount: Unmasked` and a `Localhost`
  seccomp profile.** Not run. The user namespaces feature is stable from
  Kubernetes v1.36, but [05.02][ch0502] shows it failing on the guide's kind
  node, so it was not tried here, and the other two fields were not set up. The rootless guide says `procMount:
  Unmasked` "depends on `hostUsers: false`". The `restricted` level accepts a
  `Localhost` seccomp type, where `Unconfined` is refused. Sources: the
  [rootless guide][buildkit-rootless] and the [Pod Security
  Standards][pss].
- **AppArmor `RuntimeDefault` on a node that has AppArmor.** The kind node has
  none. The kubelet rejected the field with `Cannot enforce AppArmor: AppArmor
  is not enabled on the host`, and dropping the field still built. The claim
  that the override is needed on a host that uses AppArmor rests on the
  [rootless guide][buildkit-rootless] and the [Pod Security
  Standards][pss].
- **Tag immutability on a managed registry.** The lab shows that
  `registry:3.1.4` lets a tag move. ECR's setting is covered in [14.12][ch1412].
  Artifact Registry has an `--immutable-tags` setting for Docker repositories.
  Source: [Artifact Registry settings][ar-immutable].
- **Garbage collection with the registry in read-only mode.** The lab stopped
  the registry instead. The guide says to "ensure that the registry is in
  read-only mode or not running at all". Source: the [garbage collection
  guide][registry-gc].
- **A registry with TLS and authentication.** The lab's registry is plain HTTP
  on `localhost` and the kind network, and the builds pass `--insecure`,
  `--tls-verify=false` and `registry.insecure=true`. Source: the [registry
  deployment guide][registry-deploy], which covers TLS, htpasswd and token
  authentication.
- **Signing, SBOM verification and provenance of what was built.** The lab
  signed nothing and verified nothing. [05.03][ch0503] and [15.03][ch1503] own
  them, and the lab did not open the two attestation entries of the multi-arch
  index.
- **Buildpacks and kpack, and building on a native arm64 builder.** Not run.
  kpack is a Kubernetes implementation of Cloud Native Buildpacks that builds
  OCI images with unprivileged Kubernetes primitives ([kpack][kpack]).
  [14.09][ch1409] covers Graviton. The lab measured only QEMU against native
  amd64 on a runner, and against ko's cross-compile.
- **`oras`, beyond what 07.01 and 18.11 already run.** [07.01][ch0701] copies a
  chart with `oras`, and [18.11][ch1811] pushes an evidence bundle and runs
  `oras discover`. This chapter moves images with skopeo and crane.

## Quick Reference

Test what a level admits: label a namespace `warn` at that level (here
`restricted`), then send the Job as a server dry run. The server prints the
warnings and creates nothing.

```bash
kubectl label ns p07-08-restricted pod-security.kubernetes.io/warn=restricted --overwrite
kubectl -n p07-08-restricted apply --dry-run=server -f job.yaml
```

Digests and tags:

```bash
crane digest localhost:5001/catalog:bk-cold
crane ls localhost:5001/catalog | tr '\n' ' '; echo
crane tag localhost:5001/catalog:bk-cold stable
```

Copy with the digest kept, then compare:

```bash
skopeo copy --preserve-digests --src-tls-verify=false --dest-tls-verify=false docker://p07-08-registry:5000/catalog:bk-cold docker://p07-08-registry:5000/releases/catalog:1.0.0
crane digest localhost:5001/releases/catalog:1.0.0
```

Garbage collection, with the registry stopped. Deletes need
`REGISTRY_STORAGE_DELETE_ENABLED=true`. Run the dry run first and read its
counts before the real run:

```text
registry garbage-collect [--dry-run] [--delete-untagged] [--quiet] /etc/distribution/config.yml
```

`--delete-untagged` removes every manifest that no tag names, so read the dry
run's manifest count before you use it.

This is the exception form. Use it only in a namespace that has an entry in
`security/namespace-exceptions.yaml`, and see [05.09][ch0509]. It shows the
BuildKit fields that differ from the baseline, and every other field of the
Job keeps the baseline. It is a fragment of the Job's pod template, and it is
not a form to copy into another namespace:

```yaml
spec:
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile: {type: Unconfined}
  containers:
    - name: build
      image: moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585
      securityContext:
        allowPrivilegeEscalation: true
        readOnlyRootFilesystem: true
        appArmorProfile: {type: Unconfined}
        capabilities: {drop: [ALL], add: [SETUID, SETGID]}
```

Checklist for a new builder:

- The namespace is labelled at the lowest level the builder works under, and
  its exception has a reason and an expiry within 12 months.
- No `hostPath` and no runtime socket. In a `privileged` namespace, enforce
  that with RBAC on who creates Pods and an admission policy, because the
  label no longer does.
- The builder image is pinned by digest, and you know who builds it.
- Base images are pinned by digest and bumped on a schedule, and their tag is
  still on the publisher's list.
- Every digest you pin still resolves, or a mirror you control holds the image.
- The builder container has memory and CPU requests and a memory limit.
- Cache and output go to a registry that you can garbage-collect.
- Deploys use the digest, and the digest is checked after every copy.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **A team proposes mounting the node's container socket into a builder Pod,
   because it works. Why is that worse than rootless BuildKit in a
   `privileged` namespace, and what exactly makes the BuildKit Pod need
   `privileged`?**
    <details><summary>Show answer</summary>

    A mounted socket lets the Pod start, stop and inspect every container on the
    node, including one that mounts the host filesystem, so it is control of the
    node. The BuildKit Pod needs the `privileged` level only because its spec
    sets seccomp and AppArmor to `Unconfined`, and `baseline` refuses both
    values. It is not a privileged container. It runs as UID 1000 with two
    capabilities, and its volumes are an `emptyDir` and a `configMap`, with no
    host path and no socket.

    The cost is the namespace. The `privileged` label lets any Pod there mount
    `hostPath`, so RBAC and an admission policy must guard who creates Pods
    there.

    </details>

2. **You delete a tag, then a manifest, and the volume barely shrinks. Then
   garbage collection frees about 46 MiB. Why did the deletes free almost
   nothing?**
    <details><summary>Show answer</summary>

    A delete removes a name or a manifest reference and leaves the blobs on
    disk, because layers can be shared. Garbage collection marks every blob a
    remaining manifest reaches and sweeps the rest. The lab's two deletes freed
    68 KiB together. The collection, with `--delete-untagged` and the registry
    stopped, took the volume from 525,348 KiB to 478,012 KiB, which is 47,336
    KiB.

    </details>

3. **The `baseline` namespace admits a buildah Job that runs as `runAsUser: 0`.
   Does that show buildah works as root at the baseline level?**
    <details><summary>Show answer</summary>

    No. Admission checks the spec against the level and does not run the build.
    In the lab, buildah as root was admitted at `baseline` and then failed with
    `Error during unshare(CLONE_NEWUSER): Operation not permitted`. A build runs
    only if the kernel allows the calls it makes.

    </details>

4. **A deploy script resolves `stable` once, then deploys the tag by name. Last
   week the tag moved. Which step made the deploy unsafe?**
    <details><summary>Show answer</summary>

    Deploying by name. The lab moved `stable` from one digest to another with
    `crane tag`, and the registry accepted it. The old digest still resolved.
    Resolve the tag to a digest once, check that digest, and deploy the digest.

    </details>

5. **The arm64 build under QEMU took 236 seconds and amd64 took 29. Someone
   wants to keep arm64 builds under QEMU in CI to avoid buying arm64 nodes.
   What does the lab say?**
    <details><summary>Show answer</summary>

    The arm64 `go build` step took 219.8 seconds under QEMU, against 17.2
    seconds natively, which is 12.8 times as long, and every build pays that.
    The lab is one runner, and the four earlier runs ranged from 248 to 337
    seconds, so read the ratio and not the seconds. Compare it with a native arm64 builder,
    or with a cross-compiling build as ko does: both platforms took 19 seconds
    with no emulation, though on a host whose Go cache was warm, so the 12.8
    ratio is the fair figure.

    </details>

6. **The mirror copied `busybox` and `redis` with `--preserve-digests` and
   printed `matches the list` for each. Why compare the digests again after
   `--preserve-digests` already ran?**
    <details><summary>Show answer</summary>

    `--preserve-digests` makes the copy fail when it cannot keep the digest. The
    comparison checks the result: that the mirror's tag holds the digest on your
    list. A mirror is a name that someone can overwrite, and a mismatch should
    stop the script before a Deployment pulls the wrong bytes. The lab's script
    removes the mirrored manifest and stops on a mismatch, though in the
    recorded run both digests matched.

    </details>

7. **The warm BuildKit build took 3 seconds. After a one-line edit to
   `handlers.go` it took 40, against 42 cold. Is the cache broken?**
    <details><summary>Show answer</summary>

    No. The module files did not change, so `COPY go.mod go.sum` was CACHED, but
    the edit changed the source, so `COPY . .` and the `go build` that follows
    ran again, and the compile took 17.3 seconds. On a module this small the
    compile is most of the build. The cache pays off when nothing the build reads
    changed, as with the README edit that `.dockerignore` excluded: 3 seconds,
    every step CACHED, the same digest.

    </details>

## Further reading

- **Ibryam & Huß, _Kubernetes Patterns_ 2e, ch.30, _Image Builder_.** Image
  construction and provenance as a pattern. [05.03][ch0503] cites it too.
- BuildKit, the [rootless mode guide][buildkit-rootless] and its [Kubernetes
  Job example][buildkit-job].
- buildah, the [project][buildah-repo] and its [rootless
  tutorial][buildah-tutorial].
- The Kaniko fork's [README][fork-readme].
- ko, the [configuration reference][ko-config] and the [SBOM page][ko-sbom].
- distroless, the [image list][distroless-readme] and the [support
  policy][distroless-support].
- distribution, the [garbage collection guide][registry-gc] and the
  [deployment guide][registry-deploy].
- skopeo, the [copy manual][skopeo-copy]. crane, the [command
  reference][crane-ref].
- Docker, [multi-platform builds][docker-multiplatform].
- Kubernetes, [Pod Security admission][pss-admission] and the [Pod Security
  Standards][pss].

[lab-script]: ../examples/security-lab/labs/07-08.sh
[lab-evidence]: ../examples/security-lab/evidence/07-08.txt
[lab-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50857089796
[lab-run1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50842104754
[bump-script]: ../examples/security-lab/labs/07-08-base-bump.sh
[quay-ok]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51225767567
[quay-tags]: https://github.com/podman-container-tools/image_build/blob/main/README.md
[bump-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51217179926
[distroless-drop]: https://github.com/GoogleContainerTools/distroless/commit/3833bee1afb3a82bd54d4e579ec17e52afb9b65b
[distroless-readme]: https://github.com/GoogleContainerTools/distroless/blob/main/README.md
[distroless-support]: https://github.com/GoogleContainerTools/distroless/blob/main/SUPPORT_POLICY.md
[debian-lts]: https://wiki.debian.org/LTS
[ch0007]: ../00-foundations/07-local-cluster-setup.md
[ch0101]: ../01-core-workloads/01-pods.md
[ch0501]: ../05-security/01-authn-authz-rbac.md
[ch0502]: ../05-security/02-pod-security.md
[ch0503]: ../05-security/03-supply-chain.md
[ch0507]: ../05-security/07-admission-control-and-policy-as-code.md
[ch0509]: ../05-security/09-running-security-on-a-platform-team.md
[ch0701]: 01-packaging-helm.md
[ch0703]: 03-cicd-pipeline.md
[ch1220]: ../12-kubernetes-for-machine-learning/20-bringing-a-gpu-node-into-service.md
[ch1305]: ../13-grand-capstone-bookstore-platform/05-search-and-product-discovery.md
[ch1409]: ../14-eks-in-production-a-to-z/09-arm-graviton-on-eks.md
[ch1412]: ../14-eks-in-production-a-to-z/12-supply-chain-security.md
[ch1416]: ../14-eks-in-production-a-to-z/16-developer-experience-for-k8s-teams.md
[ch1502]: ../15-day-to-day-production-ops/02-application-cicd-pipelines.md
[ch1503]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[ch1511]: ../15-day-to-day-production-ops/11-day-to-day-production-ops.md
[ch1811]: ../18-devsecops-practice/11-posture-and-compliance-as-code.md
[ch1903]: ../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md
[kaniko-upstream]: https://github.com/GoogleContainerTools/kaniko
[kaniko-fork]: https://github.com/chainguard-forks/kaniko
[kaniko-api]: https://api.github.com/repos/GoogleContainerTools/kaniko
[fork-api]: https://api.github.com/repos/chainguard-forks/kaniko
[fork-latest]: https://api.github.com/repos/chainguard-forks/kaniko/releases/latest
[fork-readme]: https://github.com/chainguard-forks/kaniko#history-and-status
[fork-releases]: https://github.com/chainguard-forks/kaniko#releases
[kaniko-builder]: https://github.com/kaniko-build/builder
[kaniko-fsutil]: https://github.com/chainguard-forks/kaniko/blob/v1.25.25/pkg/util/fs_util.go#L327-L355
[kind-mount]: https://github.com/kubernetes-sigs/kind/blob/main/images/base/files/kind/bin/mount-product-files.sh
[buildkit-release]: https://github.com/moby/buildkit/releases/tag/v0.35.2
[buildkit-job]: https://github.com/moby/buildkit/blob/v0.35.2/examples/kubernetes/job.rootless.yaml
[buildkit-rootless]: https://github.com/moby/buildkit/blob/v0.35.2/docs/rootless.md
[buildkit-readme]: https://github.com/moby/buildkit/blob/v0.35.2/README.md
[buildah-repo]: https://github.com/containers/buildah
[buildah-release]: https://github.com/containers/buildah/releases/tag/v1.46.1
[buildah-build]: https://github.com/containers/buildah/blob/v1.46.1/docs/buildah-build.1.md
[buildah-main]: https://github.com/containers/buildah/blob/v1.46.1/cmd/buildah/main.go
[buildah-tutorial]: https://github.com/containers/buildah/blob/v1.46.1/docs/tutorials/05-openshift-rootless-build.md
[buildah-overlay]: https://github.com/containers/buildah/blob/v1.46.1/imagebuildah/build_linux.go
[buildah-image-build]: https://github.com/containers/image_build/tree/main/buildah
[storage-unshare]: https://github.com/containers/storage/blob/main/pkg/unshare/unshare_linux.go
[redhat-buildah]: https://developers.redhat.com/blog/2019/08/14/best-practices-for-running-buildah-in-a-container
[docker-frontend]: https://docs.docker.com/build/buildkit/dockerfile-frontend/
[docker-seccomp]: https://docs.docker.com/engine/security/seccomp/
[docker-multiplatform]: https://docs.docker.com/build/building/multi-platform/
[ko-home]: https://ko.build/
[ko-config]: https://ko.build/configuration/
[ko-sbom]: https://ko.build/features/sboms/
[skopeo-install]: https://github.com/containers/skopeo/blob/main/install.md
[skopeo-releases]: https://github.com/containers/skopeo/releases
[skopeo-copy]: https://github.com/containers/skopeo/blob/v1.25.1/docs/skopeo-copy.1.md
[crane-ref]: https://github.com/google/go-containerregistry/blob/v0.22.1/cmd/crane/doc/crane.md
[registry-gc]: https://distribution.github.io/distribution/about/garbage-collection/
[registry-deploy]: https://distribution.github.io/distribution/about/deploying/
[ar-immutable]: https://docs.cloud.google.com/artifact-registry/docs/repositories/update-repo-settings
[kpack]: https://github.com/buildpacks-community/kpack
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[pss-admission]: https://kubernetes.io/docs/concepts/security/pod-security-admission/
[newuidmap]: https://man7.org/linux/man-pages/man1/newuidmap.1.html
[no-new-privs]: https://docs.kernel.org/userspace-api/no_new_privs.html
