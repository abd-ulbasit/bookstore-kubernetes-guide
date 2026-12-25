# 06: Flux in practice

> Flux is the second pull engine in this guide. Where Argo CD is one large
> application with a UI, Flux is a set of small controllers, each with one
> job, and every state it holds is a Kubernetes object you can read. This
> chapter runs it the way a platform team would. The release and every
> controller image are pinned by digest. Manifests travel as OCI artifacts,
> and the platform artifact's cosign signature is checked before anything is
> applied. Each tenant reconciles under its own ServiceAccount, and the
> install refuses references that cross a namespace. A Helm upgrade that fails
> rolls itself back, and a Secret stays encrypted in Git until the cluster
> decrypts it.

**Estimated time:** ~35 min read · ~30 min hands-on (the lab is scripted)

**Prerequisites:** [Part 07 ch.02](02-packaging-kustomize.md): Flux builds a
Kustomization with the same kustomize · [Part 07 ch.04](04-gitops-argocd.md):
the pull model and drift, which this chapter does not repeat · [Part 07
ch.01](01-packaging-helm.md): the chart a HelmRelease installs · [Part 05
ch.04](../05-security/04-secrets-and-cluster-hardening.md): Secrets and the
alternatives to SOPS · [Part 02
ch.06](../02-networking/06-network-policies.md): NetworkPolicy, which the
lab's namespaces use

**You'll know after this:**

- name the Flux controller that fetches each kind of source, and the one that
  applies it
- pin the Flux release and its controller images by digest, and say where each
  version comes from
- push a manifest set as an OCI artifact, sign it, and watch the source refuse
  a version that is unsigned
- explain what a Kustomization does with `dependsOn`, `prune` and drift, and
  read a HelmRelease that failed an upgrade and rolled back
- keep a Secret encrypted in Git, and have kustomize-controller decrypt it at
  apply time
- give a tenant its own ServiceAccount, and show a cross-namespace reference
  and a missing account being refused
- choose between Flux and Argo CD on the points where they differ

<!-- tags: gitops, flux, fluxcd, oci, helm, image-automation, sops, multi-tenancy, notifications, security -->

## Why this exists

[07.04](04-gitops-argocd.md) taught one pull engine. Argo CD
watches Git or an OCI artifact and makes the cluster match it. Flux is the
other CNCF graduated GitOps project. It is built from separate controllers,
and each controller has one job. The project is at
[fluxcd.io/flux](https://fluxcd.io/flux/).

The pull model and drift are taught in 07.04 and are not repeated here. This
chapter assumes that the cluster pulls its desired state, and that a change
made by hand is reverted on the next reconcile. Step 6 of the lab shows that
for Flux.

What changes with Flux is where the trust sits. The controllers hold the
credentials for Git, for the registry and for the cluster. Each of them can
do harm if it is misconfigured. So each control in this chapter answers one
of three questions: who signed this artifact, which account applies it, and
what may it refer to. The rest of the chapter follows one artifact through
those three questions.

Preview environments and fleet upgrade waves, which build on a pull engine,
are in chapter [07.07](07-preview-environments-and-upgrade-waves.md).

## Mental model

The lab installs Flux v2.10.2, published 2026-12-10
([release notes](https://github.com/fluxcd/flux2/releases/tag/v2.10.2)). The
release is a set of controllers, and each one has its own version:

| Controller | Version | What it does |
|---|---|---|
| source-controller | v1.10.3 | Fetches Git, OCI and Helm sources |
| kustomize-controller | v1.10.3 | Applies Kustomize output |
| helm-controller | v1.7.3 | Installs and upgrades Helm releases |
| notification-controller | v1.10.2 | Sends events out, receives webhooks |
| image-reflector-controller | v1.3.1 | Scans a registry for image tags |
| image-automation-controller | v1.3.1 | Commits new image tags to Git |

The two image controllers are not installed by default. The lab passes
`--components-extra` to `flux install` to add them. The release also includes
source-watcher v2.3.2, which the lab does not install.

The objects use these API versions. Sources, Kustomization, and the image and
notification kinds are `v1`. HelmRelease is the exception, at
`helm.toolkit.fluxcd.io/v2`. The [Kustomization docs][kust] advise an
interval of at least 60 seconds, so with that setting a drift is corrected
within about a minute at worst.

A Flux install is a graph of objects. A source object names where the files
live. The source-controller fetches them and stores the result as an artifact.
A consumer object, a Kustomization or a HelmRelease, names a source and
applies what the artifact holds. The Diagrams section draws the graph.

Two settings from the upstream multi-tenancy setup apply in the lab. The
controllers run with `--no-cross-namespace-refs=true`, so a consumer cannot
name a source in another namespace. The kustomize-controller and the
helm-controller also run with `--default-service-account=default`, so an
object with no ServiceAccount applies as `default` in its own namespace. The
[multi-tenancy page][mt] lists the flags.

Flux has no user interface of its own. The project's
[FAQ][faq] lists third-party dashboards. This chapter uses the `flux` CLI and
`kubectl` only, so every state you see in the lab is a Kubernetes object you
can read and check.

The hops a change takes from Git to a Pod are walked in [One reconcile, step
by step](#one-reconcile-step-by-step). Each hop is a place where a control can
stop a change, and the status of each object is the record. Read it after
every lab step to see which hop acted.

## Threats and controls

Each row names the lab step that runs its control, with one exception that
the row marks as not run. Read that step's output before you trust the row.

| Threat | Control taught here | Goes deeper |
|---|---|---|
| Unsigned artifact | Cosign check at the source (step 8) | [15.03][c1503] |
| Tenant escapes or runs as admin | Impersonated ServiceAccount (steps 15, 16) | AppProject in [07.04](04-gitops-argocd.md) |
| Source in another namespace | No cross-namespace references (step 16) | AppProject in [07.04](04-gitops-argocd.md) |
| Secrets in Git | SOPS with age, decrypted at apply (step 12) | [05.04][c0504], [11.11][c1111] |
| Compromised controller pod | `restricted` Pod Security on the Flux namespace (step 3) | [05.02](../05-security/02-pod-security.md) |
| Git write credential held by image automation | Scope it to one repository. Not run: step 13 pushed with the Gitea admin password | [05.04][c0504] |
| Bad Helm upgrade | Rollback when the upgrade fails (step 10) | [07.01](01-packaging-helm.md) |
| Drift from the Git state | Reconcile reverts the change (steps 6, 9) | [07.04](04-gitops-argocd.md) |

The table does not list every risk that comes with a GitOps engine. A
signature proves that someone holding the signing key built the artifact. It
does not prove that the change is a good one. Review of the change, and branch
protection on the repository, come before any of the controls here. The
controls in this chapter limit what a change can do once it is accepted.

Two controls need a warning before the lab. The tenant that `flux create
tenant` exports in step 15 is bound to `cluster-admin` inside its own
namespace. That is the namespace and nothing wider, but it is still every verb
on every resource there, so a real tenant gets a narrower Role. The Quick
Reference shows one. The Git write credential that image automation holds
(step 13) can change what the cluster applies next, so scope it to the one
repository it needs. The lab did not run that scoping: step 13 pushes with the
Gitea admin password.

The controllers' own security comes from the install. The upstream
[install manifest][inst] labels its namespace `warn: restricted` only, which
warns and does not refuse. Each controller container sets
`allowPrivilegeEscalation: false`, drops `ALL` capabilities, uses a read-only
root filesystem, runs as non-root and uses the `RuntimeDefault` seccomp
profile. Pod Security judges a Pod when it is created, so a label added after
the Deployments exist would prove nothing about the Pods already running. The
lab therefore puts `enforce` on the namespace in the same apply that creates
it, and the namespace is applied before the Deployments (step 3). All six
controllers started under `enforce`, so no registry entry is needed.

That control limits the container on the node. It does not limit what a
controller may write through the API, because the install binds the
`kustomize-controller` and `helm-controller` accounts to `cluster-admin`. The
ServiceAccount of each tenant is what limits a tenant's writes (step 15).

## Diagrams

### The Flux object graph (Mermaid)

Read the arrows as the direction of data. A source is fetched by the
source-controller, and each consumer takes its artifact from there. The
notification and image controllers sit around the main path, drawn with dashed
arrows where they only observe or notify.

```mermaid
flowchart LR
  git[(Git repository)] -->|GitRepository| sc
  oci[(OCI registry)] -->|OCIRepository| sc
  hr[(Helm repository)] -->|HelmRepository| sc
  subgraph flux-system
    sc[source-controller]
    kc[kustomize-controller]
    hc[helm-controller]
    nc[notification-controller]
    ir[image-reflector-controller]
    ia[image-automation-controller]
  end
  sc -->|artifact| kc
  sc -->|chart artifact| hc
  kc --> cluster[(Cluster)]
  hc --> cluster
  ir -.->|scans tags| oci
  ir --> ia
  ia -.->|commits to| git
  nc -.->|alerts| sink[Alert sinks]
  hook[Webhook senders] -.->|Receiver| nc
  %% order: git ia
  %% order: oci ir
```

### One artifact, three checks (ASCII)

Each check sits at a different hop. The first runs when the source is fetched.
The second runs when the consumer applies. The third runs when a reference is
resolved.

```
  one OCI artifact, one reference, three checks

  registry: app-config:1.1.0 (cosign signature)
        |
        v
  [1] SOURCE: the signature is checked where the artifact is fetched
        |     OCIRepository spec.verify, provider cosign,
        |     public key in a Secret. Failure: VerificationError.
        v
  [2] APPLY: the apply runs as an account, not as admin
        |     Kustomization spec.serviceAccountName: tenant-a
        |     with no name, the namespace's default account
        v
  [3] REFERENCE: a consumer cannot name a source elsewhere
              a sourceRef in another namespace is refused
              (--no-cross-namespace-refs=true)
```

A check that fails stops that artifact and leaves the last good state in
place. Step 8 shows the first check refusing an unsigned version, while the
site keeps serving the signed 1.1.0. Step 16 shows the third check refusing a
cross-namespace reference, and the second check refusing an apply that would
run as the namespace's `default` account.

## Hands-on: Flux on one kind node

**Run it with its script.** The blocks below show what
[labs/07-06.sh](../examples/security-lab/labs/07-06.sh) runs, so do not paste
them as they stand.

This section runs Flux on a kind cluster with one node. Flux pulls a
manifest set from a registry, verifies its signature and applies it. It then
installs a chart, decrypts a Secret from Git, commits an image bump, sends and
receives events, and reconciles a tenant under limits. Steps 8, 10 and 16
are deliberate: each one makes a control refuse something, and the refusal is
the result.

### Lab header

- **Tier:** A, kind on your machine. Run the script only against a kind
  cluster you own. It refuses a context that does not start with `kind-`,
  a cluster that already holds Flux definitions, and any cluster that has a
  `p07-06-` namespace. It also refuses to start if one of the local ports
  5055, 3055 or 9392 is already in use, so it never writes to a registry or
  Git server of yours that listens there.
- **Cluster:** kind, one node, made from the restricted-by-default config of
  [00.07](../00-foundations/07-local-cluster-setup.md): a namespace with no
  Pod Security label falls back to `restricted`. The lab labels every
  namespace it uses anyway, so the result does not depend on that default.
- **Versions:** Kubernetes v1.37.0, kind v0.33.0, kubectl v1.37.2, Helm
  v3.22.1, Flux v2.10.2, cosign v3.1.7, sops v3.13.3, age v1.4.0, Gitea
  28.5.0 (rootless image) and distribution 3.1.4 for the registry.
- **Recording:** a runner recording from a GitHub-hosted runner, 4 vCPU and
  about 16 GiB of memory. The [run][run2] is attempt 1 at commit 0750f13b,
  and the job took about 15 minutes. There were three harness runs. This is
  run 3, the rerun after review, and run 3 is the evidence.
- **Script:** [labs/07-06.sh](../examples/security-lab/labs/07-06.sh)
- **Transcript:** [evidence/07-06.txt][1]
- **Footprint:** measured in step 17.
- **Cleanup:** the script deletes the Kustomizations and HelmReleases first,
  so prune and Helm remove what they applied. It then uninstalls Flux, deletes
  the nine namespaces, and step 18 counts what is left. Docker is used only to
  read the node container's memory, and the script refuses a remote Docker
  engine.

The script's own comments say what it does in order. It runs 18 steps, and
the three parts of this section follow them. The blocks below are copied from
it. Names in capitals such as `$PF_REG`, `$D1`, `$GP` and `$AGE_PUB` are
variables of the script, and `push`, `tarsha` and `teardown` are its
functions. To run a block by hand, set what it uses first. The cosign blocks in step 4
also read `COSIGN_PASSWORD`, which the script exports as a lab-only throwaway
value (see step 4).

What did not work the first time, so you know what the script already
avoids:

- cosign v3 refused `--tlog-upload=false` alone. It also needs
  `--use-signing-config=false`.
- bash 3.2, the bash that macOS ships, has no `declare -A`, so the script uses
  no associative arrays.
- The API rejected two tenant Kustomizations in run 1, because `spec.prune` is
  required.
- A wait polled `status.lastAppliedRevision`, which a HelmRelease does not
  have, and ran out its 300 seconds although the release had succeeded.
- The leak check read `chart@0.1.0` and the commit author addresses as email
  addresses, and flagged five of them in run 1. The script's `run` helper now
  prints `chart 0.1.0`, and the Git identities end in `@localhost`.
- Debugging on a shared Docker engine was abandoned, because other clusters on
  it pushed the load too high. Only the harness runs are evidence.

### Part A: install, then manifests as signed OCI artifacts

Step 2 is script-only. The registry, Gitea and the event sink are plain
Deployments, Services and NetworkPolicies in `labs/07-06.sh`, all at
`restricted`, and the chapter shows their output and not their YAML. Every
other manifest in the three parts is shown in full, or says why it is not.

#### 1. Pinned tools

The lab downloads flux, cosign, sops and age, and its `get` function stops
with exit 2 unless the file matches a SHA-256 written in the script. The lab
pins Flux v2.10.2, cosign v3.1.7, sops v3.13.3 and age v1.4.0. For Flux,
cosign and sops the hash is in the release's checksums file: [Flux][2],
[cosign][2b] and [sops][2c]. age publishes none, so the lab uses the asset
digest GitHub shows for [age v1.4.0][3].

```bash
flux --version; cosign version 2>&1 | grep GitVersion; sops --version 2>&1 | head -1; age --version; helm version --short; kubectl version --client | head -1
```

<!-- gate: output -->
```
flux version 2.10.2
GitVersion:    v3.1.7
sops 3.13.3 (latest)
v1.4.0
v3.22.1+gd6c1a0e
Client Version: v1.37.2

kubectl context: kind-bookstore
```

#### 2. Namespaces, a registry and Gitea (script-only)

The script creates eight namespaces, each labelled `restricted` for enforce,
audit and warn. Flux makes the ninth, in step 3. The registry, Git and notify
namespaces each get a default-deny ingress policy and one allow from the Flux
namespace. The helm and auto namespaces get a default deny for ingress and
egress. The app namespace gets its default deny from the artifact in step 4.
Three workloads run:

- the registry, `ghcr.io/distribution/distribution:3.1.4`, pinned by digest;
- Gitea, `docker.io/gitea/gitea:28.5.0-rootless`, pinned by digest, as a plain
  Deployment with SQLite, SSH off and user 1000;
- a busybox `httpd` sink that receives the notifications in step 14.

The Gitea Helm chart was not run. Its `deployment.gitea.securityContext`
defaults to `{}` and the restricted fields are commented-out examples, so a
restricted install needs values of its own
([chart values][4]). A plain Deployment keeps every field on the page you
are reading, and the lab pins it by digest.

The script prints this when the three workloads are up:

<!-- gate: output -->
```
Waiting for deployment "registry" rollout to finish: 0 of 1 updated replicas are available...
deployment "registry" successfully rolled out
Waiting for deployment "gitea" rollout to finish: 0 of 1 updated replicas are available...
deployment "gitea" successfully rolled out
deployment "sink" successfully rolled out
```

#### 3. Install Flux with the lockdown flags

Generate the install manifest with `flux install --export`. `--components`
lists the four core controllers. `--components-extra` adds the two image
controllers, which `flux install` does not install by default.

```bash
flux install --namespace=p07-06-flux --components=source-controller,kustomize-controller,helm-controller,notification-controller --components-extra=image-reflector-controller,image-automation-controller --export > flux.yaml; grep -c '^kind: Deployment' flux.yaml; grep 'image: ghcr.io' flux.yaml | sort
```

<!-- gate: output -->
```
6
        image: ghcr.io/fluxcd/helm-controller:v1.7.3
        image: ghcr.io/fluxcd/image-automation-controller:v1.3.1
        image: ghcr.io/fluxcd/image-reflector-controller:v1.3.1
        image: ghcr.io/fluxcd/kustomize-controller:v1.10.3
        image: ghcr.io/fluxcd/notification-controller:v1.10.2
        image: ghcr.io/fluxcd/source-controller:v1.10.3
```

The export names each controller image by tag. A `sed` loop in the script
adds the digest to each image line, using the six digests written in the
script. A kustomization then adds the lockdown flags from the
[multitenancy guide][5] with two JSON patches, and a third patch that puts
the `restricted` labels on the Flux namespace:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - flux.yaml
patches:
  - target:
      kind: Deployment
      name: "(kustomize-controller|helm-controller|notification-controller|image-reflector-controller|image-automation-controller)"
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --no-cross-namespace-refs=true
  - target:
      kind: Deployment
      name: "(kustomize-controller|helm-controller)"
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --default-service-account=default
  - target:
      kind: Namespace
      name: p07-06-flux
    patch: |
      apiVersion: v1
      kind: Namespace
      metadata:
        name: p07-06-flux
        labels:
          pod-security.kubernetes.io/enforce: restricted
          pod-security.kubernetes.io/audit: restricted
          pod-security.kubernetes.io/warn: restricted
```

`--no-cross-namespace-refs=true` goes on five controllers: kustomize,
helm, notification and the two image controllers. It makes each one refuse
a reference to an object in another namespace.
`--default-service-account=default` goes on kustomize-controller and
helm-controller. It makes an object with no `serviceAccountName` run as the
`default` account of its own namespace, which has no rights.

The upstream `install.yaml` labels its namespace with
`pod-security.kubernetes.io/warn: restricted` only, so it warns and does not
enforce. Pod Security judges a Pod when it is created, so the label has to
exist before the Deployments do. The third patch sets `enforce`, `audit` and
`warn` at `restricted` on the Namespace object, and `kubectl apply -k` applies
a Namespace before the Deployments. The six controllers are then created under
`enforce` and run unchanged, so they need no registry entry. Because the
default account has no rights, every platform object in the Flux namespace
names `serviceAccountName: kustomize-controller` or `helm-controller`. The
install binds those two accounts to `cluster-admin`, and an object that names
neither fails closed.

Apply the kustomization and wait for the rollout:

```bash
kubectl apply -k . | grep -c created; kubectl -n p07-06-flux rollout status deploy --timeout=300s 2>&1 | tail -6
```

<!-- gate: output -->
```
39
Waiting for deployment "kustomize-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "kustomize-controller" successfully rolled out
Waiting for deployment "notification-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "notification-controller" successfully rolled out
Waiting for deployment "source-controller" rollout to finish: 0 of 1 updated replicas are available...
deployment "source-controller" successfully rolled out
```

Check that the flags reached the kustomize-controller container:

```bash
kubectl -n p07-06-flux get deploy kustomize-controller -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}'
```

<!-- gate: output -->
```
--events-addr=http://notification-controller.$(RUNTIME_NAMESPACE).svc.cluster.local./
--watch-all-namespaces=true
--log-level=info
--log-encoding=json
--enable-leader-election
--no-cross-namespace-refs=true
--default-service-account=default
```

Then check the image, the pods and the enforce level:

```bash
kubectl -n p07-06-flux get deploy kustomize-controller -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'; kubectl -n p07-06-flux get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[0-9a-f]{8,10}-[a-z0-9]{5}//'; echo "namespace enforce level: $(kubectl get ns p07-06-flux -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
```

<!-- gate: output -->
```
ghcr.io/fluxcd/kustomize-controller:v1.10.3@sha256:1602681c9415de22d3dd9164b9e12713716e82856e1010c383b5f6dd3d5ccf4d
helm-controller 1/1 Running
image-automation-controller 1/1 Running
image-reflector-controller 1/1 Running
kustomize-controller 1/1 Running
notification-controller 1/1 Running
source-controller 1/1 Running
namespace enforce level: restricted
```

#### 4. Push, sign and reconcile an artifact

Flux can read a manifest set from an OCI registry, the way a container runtime
reads an image. The lab pushes one directory per version. Version 1.0.0
holds a `base` directory and an `app` directory. The base holds a
default-deny NetworkPolicy and two ConfigMaps. The Kustomizations in step 5
apply it into `p07-06-app`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: site
data:
  index.html: "bookstore config 1.0.0"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: legacy
data:
  note: "removed in 1.1.0"
```

The `app` directory holds one Deployment, `web`, which serves the `site`
ConfigMap with busybox `httpd`. It carries the baseline in full. It needs no
writable path, because the ConfigMap volume is read-only and `httpd` writes
nothing, so it has no `/tmp` volume:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 2
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: web
          image: docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36.1
          command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          ports:
            - containerPort: 8080
          resources:
            requests:
              cpu: 10m
              memory: 8Mi
            limits:
              memory: 32Mi
          readinessProbe:
            httpGet:
              path: /
              port: 8080
          volumeMounts:
            - name: site
              mountPath: /www
      volumes:
        - name: site
          configMap:
            name: site
```

`flux push artifact` builds the artifact from a directory and, with `-o
json`, prints the digest of the result. The lab wraps it in a `push` function
that takes a tag and a directory. `--revision` is a label the lab sets, in the
form `tag@sha1:<hash of the directory>`. `--insecure-registry` allows plain
HTTP, which is safe here only because the registry is in the cluster and
reached over a port-forward. The script opens that forward once, on the local
port in `$PF_REG`, which is 5055:

```bash
kubectl -n p07-06-registry port-forward svc/registry 5055:5000 &
```

The function itself:

```bash
push() { # push TAG DIR: push the directory as an artifact, print the digest
  flux push artifact oci://localhost:$PF_REG/app-config:$1 --path=$2 --insecure-registry \
    --source="lab-script" --revision="$1@sha1:$(tarsha $2)" -o json | jq -r .digest
}
```

`tarsha` is another script helper. It hashes the directory as a tar stream:
`tar -cf - DIR | shasum | cut -d" " -f1`. The script uses `sha1sum` where it
exists.

Push version 1.0.0 and list what the registry holds:

```bash
D1=$(push 1.0.0 v1); echo "pushed 1.0.0 as $D1"; flux list artifacts oci://localhost:$PF_REG/app-config --insecure-registry 2>&1 | head -5
```

<!-- gate: output -->
```
pushed 1.0.0 as sha256:d3c0df711af71f59b826d14d9f06488c522cbeac03a510e0939b1497b0b3e6c1
ARTIFACT                        DIGEST                                                                  SOURCE      REVISION                                            
localhost:5055/app-config:1.0.0 sha256:d3c0df711af71f59b826d14d9f06488c522cbeac03a510e0939b1497b0b3e6c1 lab-script  1.0.0@sha1:ce950c5f2526fa9ecb45ce91d4e00b759119c9f6
```

A pushed artifact is not trusted yet. Sign the digest with cosign, using a
key pair generated for the lab. The signature is pushed next to the
artifact, in the same repository. The `--use-signing-config=false` flag is
needed with cosign v3 when you pass `--tlog-upload=false`, and
`--tlog-upload=false` keeps the signature out of the public transparency
log, which a throwaway lab key does not need. A real key needs the thought
that [chapter 15.03][8] gives it.

The script exports a throwaway password for the lab key before it generates
the pair. Without it, `cosign generate-key-pair` waits for a password at a
prompt you cannot see, because the block discards its output, and
`cosign sign` asks for the password as well. The value is for this lab only.
Use a real secret for a real key:

```bash
export COSIGN_PASSWORD=lab-throwaway
```

```bash
cosign generate-key-pair >/dev/null 2>&1; ls cosign.key cosign.pub; cosign sign --key cosign.key --use-signing-config=false --tlog-upload=false --yes localhost:$PF_REG/app-config@$D1 2>&1 | grep -v deprecated | tail -3
```

<!-- gate: output -->
```
cosign.key
cosign.pub
Signing artifact...
Pushing signature to: localhost:5055/app-config
```

The public key goes into a Secret named `cosign-pub` in `p07-06-flux`. The key
name in the Secret must end in `.pub`, because that is the suffix
source-controller looks for. The Secret holds a public key only, so a
command is enough:

```bash
kubectl -n p07-06-flux create secret generic cosign-pub --from-file=cosign.pub=cosign.pub
```

The OCIRepository points at the registry over HTTP, so it sets
`insecure: true`. It follows the highest version that matches `ref.semver`,
and it verifies each artifact with the cosign provider and the Secret. It is
a source, not a workload, so the pod baseline does not apply to it:

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: app-config
  namespace: p07-06-flux
spec:
  interval: 1m
  url: oci://registry.p07-06-registry.svc.cluster.local:5000/app-config
  insecure: true
  ref:
    semver: ">=1.0.0"
  verify:
    provider: cosign
    secretRef:
      name: cosign-pub
```

`interval` and `ref.semver` are the lab's values, not a recommendation for
production. The [OCIRepository reference][6] lists every field.

#### 5. dependsOn: order, shown by getting it wrong

The `app` Kustomization depends on `app-base`. `spec.dependsOn` makes Flux
apply a Kustomization only after the ones it names are ready. The lab applies
`app` before `app-base` on purpose, so you can see it refuse to proceed. Both
Kustomizations reconcile as `kustomize-controller`, which is the account the
install binds to `cluster-admin`, and both prune what they stop rendering.
`app` also names the Deployment it must see healthy:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: app
  namespace: p07-06-flux
spec:
  interval: 1m
  timeout: 2m
  retryInterval: 15s
  serviceAccountName: kustomize-controller
  sourceRef:
    kind: OCIRepository
    name: app-config
  path: ./app
  targetNamespace: p07-06-app
  prune: true
  dependsOn:
    - name: app-base
  healthChecks:
    - apiVersion: apps/v1
      kind: Deployment
      name: web
      namespace: p07-06-app
```

```bash
kubectl -n p07-06-flux get kustomization app -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}{"\n"}'
```

<!-- gate: output -->
```
dependency 'p07-06-flux/app-base' not found: kustomizations.kustomize.toolkit.fluxcd.io "app-base" not found
```

`app` is held back, and its message names what it waits for. Now apply
`app-base`. It sets `wait: true`, which makes the Kustomization wait until
every object it applied is ready:

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: app-base
  namespace: p07-06-flux
spec:
  interval: 1m
  serviceAccountName: kustomize-controller
  sourceRef:
    kind: OCIRepository
    name: app-config
  path: ./base
  targetNamespace: p07-06-app
  prune: true
  wait: true
```

Both Kustomizations became Ready about 22 seconds later, and the source
shows the revision it stored:

```bash
flux get sources oci -n p07-06-flux; flux get kustomizations -n p07-06-flux
```

<!-- gate: output -->
```
NAME        REVISION                SUSPENDED   READY   MESSAGE                                            
app-config  1.0.0@sha256:d3c0df71   False       True    stored artifact for digest '1.0.0@sha256:d3c0df71'
NAME        REVISION                SUSPENDED   READY   MESSAGE                                 
app         1.0.0@sha256:d3c0df71   False       True    Applied revision: 1.0.0@sha256:d3c0df71
app-base    1.0.0@sha256:d3c0df71   False       True    Applied revision: 1.0.0@sha256:d3c0df71
```

The source records the verification in its `SourceVerified` condition:

```bash
kubectl -n p07-06-flux get ocirepository app-config -o jsonpath='{.status.conditions[?(@.type=="SourceVerified")].message}{"\n"}'
```

<!-- gate: output -->
```
verified signature of revision 1.0.0@sha256:d3c0df711af71f59b826d14d9f06488c522cbeac03a510e0939b1497b0b3e6c1
```

source-controller v1.10.3 verifies cosign v2 style signatures and cosign v3
bundles. It looks for a bundle first and falls back to the v2 check. The
[source-controller code][7] shows both paths, and the lab's v3 cosign
signed this artifact without trouble.

When both `wait: true` and `healthChecks` are set, `healthChecks` is
ignored. Use `healthChecks` to name the objects to check, and leave `wait`
off, as `app` does. The [Kustomization reference][9] has both fields.

#### 6. Drift correction

A manual change in the cluster is not kept. Scale the `web` Deployment
from 2 to 4 by hand:

```bash
kubectl -n p07-06-app scale deploy/web --replicas=4; kubectl -n p07-06-app get deploy web -o jsonpath='replicas after the edit: {.spec.replicas}{"\n"}'
```

<!-- gate: output -->
```
deployment.apps/web scaled
replicas after the edit: 4
```

On its next reconcile the Kustomization runs a server-side apply dry run,
which finds that the field differs from the artifact, and it applies the
artifact's value again. The lab waited about 64 seconds, a little over the
1 minute interval:

```bash
kubectl -n p07-06-app get deploy web -o jsonpath='replicas after drift correction: {.spec.replicas}{"\n"}'; kubectl -n p07-06-app get deploy web -o jsonpath='{.metadata.managedFields[*].manager}{"\n"}'
```

<!-- gate: output -->
```
replicas after drift correction: 2
kustomize-controller kube-controller-manager
```

The replica count is back at 2, the value in the artifact. The `managedFields`
line lists `kustomize-controller` as a manager of the Deployment, and the
`kubectl` that made the manual edit is no longer in the list. Flux took the
field back. Because it applies with server-side apply, it owns the fields the
artifact sets. A field that the artifact never sets is not one it corrects,
and the lab did not test that case.

The reconcile interval sets how quickly a drift is corrected, and the
reference advises a minimum of 60 seconds for a Kustomization
([Kustomization reference][9]). To stop Flux touching one object on purpose,
for example while you debug it, the reference documents the annotation
`kustomize.toolkit.fluxcd.io/reconcile: disabled`. The lab did not run it.

#### 7. prune: a new version removes an object

Version 1.1.0 is signed and drops the `legacy` ConfigMap. Before the
push, the namespace holds three ConfigMaps:

```bash
kubectl -n p07-06-app get cm
```

<!-- gate: output -->
```
NAME               DATA   AGE
kube-root-ca.crt   1      2m19s
legacy             1      86s
site               1      86s
```

Reconcile the source and the Kustomization, then list the ConfigMaps
again:

```bash
flux reconcile source oci app-config -n p07-06-flux | tail -2; flux reconcile kustomization app-base -n p07-06-flux | tail -1; kubectl -n p07-06-app get cm
```

<!-- gate: output -->
```
► annotating OCIRepository app-config in p07-06-flux namespace
✔ OCIRepository annotated
◎ waiting for OCIRepository reconciliation
✔ fetched revision 1.1.0@sha256:8fe25ed45799a02da48ad1f994903f5decdd1f612235b944e45c41844a5d5b46
► annotating Kustomization app-base in p07-06-flux namespace
✔ Kustomization annotated
◎ waiting for Kustomization reconciliation
✔ applied revision 1.1.0@sha256:8fe25ed45799a02da48ad1f994903f5decdd1f612235b944e45c41844a5d5b46
NAME               DATA   AGE
kube-root-ca.crt   1      2m23s
site               1      90s
```

`legacy` is gone. `app-base` has `spec.prune: true`, and prune deletes an
object that a newer revision no longer renders. Flux finds it from the
inventory it keeps of what it applied. Without prune, `legacy` would stay in
place. An object can opt out with the annotation
`kustomize.toolkit.fluxcd.io/prune: disabled`, described in the
[Kustomization reference][9] and not run in the lab.

#### 8. Deliberate: an unsigned version is refused

This step is deliberate. The script pushes version 1.2.0 without a
signature. The `semver` range `>=1.0.0` makes 1.2.0 the newest version, so
the source tries it. source-controller checks the signature before it stores
the artifact, so the unsigned version is refused and the last good version
stays in service.

```bash
flux reconcile source oci app-config -n p07-06-flux 2>&1 | tail -3; kubectl -n p07-06-flux get ocirepository app-config -o jsonpath='ready={.status.conditions[?(@.type=="Ready")].status} serving={.status.artifact.revision}{"\n"}{.status.conditions[?(@.type=="SourceVerified")].message}{"\n"}'
```

<!-- gate: output -->
```
✔ OCIRepository annotated
◎ waiting for OCIRepository reconciliation
✗ context deadline exceeded
ready=False serving=1.1.0@sha256:8fe25ed45799a02da48ad1f994903f5decdd1f612235b944e45c41844a5d5b46
failed to verify the signature using provider 'cosign': no matching signatures were found for 'registry.p07-06-registry.svc.cluster.local:5000/app-config@sha256:856081345957b8fba9567d6c5c712baf35b4ab1190fed5deeacc37abcd2de37f'
```

The OCIRepository is `Ready=False`. Its `SourceVerified` condition holds
the reason: no signature matched the digest of 1.2.0. The `flux reconcile`
command stopped with `context deadline exceeded`, because the new revision
never became ready. The status still serves 1.1.0, so the Kustomizations
still apply 1.1.0. Check the ConfigMap that version 1.1.0 wrote:

```bash
kubectl -n p07-06-app get cm site -o jsonpath='{.data.index\.html}{"\n"}'
```

<!-- gate: output -->
```
bookstore config 1.1.0
```

The failed signature check removed nothing. It kept the unsigned version
from being stored, and the 1.1.0 objects stayed in place.

### Part B: a HelmRelease, Git and image automation

Part B covers the three ways Flux brings change into a cluster after the
install in the first part: a Helm chart pulled from a registry, a Git source
that holds an encrypted secret, and image automation that writes a newer
image back to Git. Each step uses the same cluster and the same Flux
v2.10.2 install. The deliberate failure in step 10 is labelled as one.

#### 9. A chart in the registry and a HelmRelease with drift detection

A Helm chart can live in an OCI registry, next to your images. The chart in
this step is `demo`, version 0.1.0, and it installs one Deployment. Its
`Chart.yaml` and `values.yaml` are short. The `readyFile` value is the file
the Deployment's readiness probe reads, and steps 10 and 11 change it:

```yaml
apiVersion: v2
name: demo
version: 0.1.0
appVersion: "1.0"
```

```yaml
image: docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36.1
readyFile: /tmp/ready
```

The chart's template is the Deployment below with three values replaced by
template actions: `.Release.Name` for the name and the labels, `.Values.image`
for the image and `.Values.readyFile` for the path the probe reads. The chapter
shows the manifest that Helm renders, because the gates read a block that
holds `{{` as Helm text and cannot judge it. The template is in
`labs/07-06.sh`. The container touches `/tmp/ready` when it starts, and the
probe runs `cat /tmp/ready`, so the pod becomes ready within one probe
period. It carries the baseline, with `/tmp` as an `emptyDir` so that the
touch works on a read-only root:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: demo
spec:
  replicas: 1
  selector:
    matchLabels:
      app: demo
  template:
    metadata:
      labels:
        app: demo
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: demo
          image: docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36.1
          command: ["sh", "-c", "touch /tmp/ready; sleep 3600"]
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
              memory: 32Mi
          readinessProbe:
            exec:
              command: ["cat", "/tmp/ready"]
            periodSeconds: 5
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
```

The script packages the chart and pushes it to the registry over the
port-forward. `PF_REG` holds the local port, and `--plain-http` makes Helm use
HTTP for the push:

```bash
helm push pkg/demo-0.1.0.tgz oci://localhost:$PF_REG/charts --plain-http 2>&1 | grep -E 'Pushed|Digest'
```

<!-- gate: output -->
```text
Pushed: localhost:5055/charts/demo:0.1.0
Digest: sha256:0342356cb890c28144e185080db042b623531fe02b33761d15f561535b80ca07
```

The cluster reads the chart through a `HelmRepository` of type `oci`.
`insecure: true` allows the plain HTTP connection to the in-cluster registry.
Read the HelmRelease field by field after the manifests:

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: charts
  namespace: p07-06-flux
spec:
  type: oci
  interval: 1m
  url: oci://registry.p07-06-registry.svc.cluster.local:5000/charts
  insecure: true
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: demo
  namespace: p07-06-flux
spec:
  interval: 1m
  timeout: 45s
  serviceAccountName: helm-controller
  releaseName: demo
  targetNamespace: p07-06-helm
  storageNamespace: p07-06-helm
  chart:
    spec:
      chart: demo
      version: "0.x"
      interval: 1m
      sourceRef:
        kind: HelmRepository
        name: charts
  driftDetection:
    mode: enabled
  install:
    remediation:
      retries: 2
  upgrade:
    remediation:
      retries: 1
      strategy: rollback
  rollback:
    cleanupOnFail: true
```

- `version: "0.x"` is a semver range. The release follows the highest 0.x
  chart in the registry, so pushing a newer chart is the whole upgrade.
- `timeout: 45s` is how long Helm waits for the release to become ready. The
  default is 5 minutes.
- `serviceAccountName: helm-controller` makes helm-controller impersonate that
  account. Without it a HelmRelease runs as cluster admin
  ([HelmRelease reference][hr]). The account is the one the install binds to
  `cluster-admin`, so the lab does not narrow anything here. A tenant's
  HelmRelease names the tenant's account, as step 15 does for Kustomizations.
- `targetNamespace` is where the chart's objects go, and `storageNamespace`
  is where Helm keeps its release Secrets. Here both are `p07-06-helm`.
- `driftDetection.mode: enabled` makes Flux correct drift, not only report it.
  The other mode, `warn`, reports drift and changes nothing. Detection uses a
  server-side apply dry run, and a correction emits an Event.
- `install.remediation.retries: 2` lets a failed first install retry twice.
- `upgrade.remediation` retries a failed upgrade once, and `strategy:
  rollback` returns the release to its last good revision. The defaults are 0
  retries and the `rollback` strategy. `remediateLastFailure` defaults to
  false, and to true when retries are above 0.
- `rollback.cleanupOnFail: true` deletes the resources that a failed rollback
  created.

The first install succeeds. Check the release and the Deployment:

```bash
flux get helmreleases -n p07-06-flux; kubectl -n p07-06-helm get deploy demo
```

<!-- gate: output -->
```text
NAME    REVISION    SUSPENDED   READY   MESSAGE                                                                      
demo    0.1.0       False       True    Helm install succeeded for release p07-06-helm/demo.v1 with chart demo 0.1.0    
NAME   READY   UP-TO-DATE   AVAILABLE   AGE
demo   1/1     1            1           8s
```

The output shows the chart as `demo 0.1.0`, with a space, where Helm's own
text has an at sign. The script's `run` helper rewrites it, because the
evidence gate reads `name@1.2.3` as an email address.

Now the drift. Scale the Deployment by hand, from one replica to three:

```bash
kubectl -n p07-06-helm scale deploy/demo --replicas=3; kubectl -n p07-06-helm get deploy demo -o jsonpath='replicas after the edit: {.spec.replicas}{"\n"}'
```

<!-- gate: output -->
```text
deployment.apps/demo scaled
replicas after the edit: 3
```

Wait about a minute for the drift check to run. The lab's wait was about
61 seconds. Then read the replica count again and the events for the
HelmRelease:

```bash
kubectl -n p07-06-helm get deploy demo -o jsonpath='replicas after drift detection: {.spec.replicas}{"\n"}'; kubectl -n p07-06-flux get events --field-selector involvedObject.kind=HelmRelease --no-headers 2>&1 | tail -3 | cut -c1-200
```

<!-- gate: output -->
```text
replicas after drift detection: 1
65s   Normal    InstallSucceeded   helmrelease/demo   Helm install succeeded for release p07-06-helm/demo.v1 with chart demo 0.1.0
2s    Warning   DriftDetected      helmrelease/demo   Cluster state of release p07-06-helm/demo.v1 has drifted from the desired state:...
2s    Normal    DriftCorrected     helmrelease/demo   Cluster state of release p07-06-helm/demo.v1 has been corrected:...
```

The Deployment is back at 1 replica, the value in the chart. Flux recorded
the change as a `DriftDetected` Event of type `Warning`, and the correction as
a `DriftCorrected` Event of type `Normal`. The `cut` command trims each
message to 200 columns, so two of them end in `...`. This is the Helm
counterpart of step 6, and it is the difference from running `helm upgrade`
by hand: Helm itself never looks at the cluster again after the release is
installed, and helm-controller does ([HelmRelease reference][hr]).

#### 10. Deliberate: an upgrade that fails and is rolled back

This step is a failure on purpose. The script publishes chart 0.2.0, which
changes two lines of the chart: the version, and `readyFile: /tmp/missing` in
`values.yaml`. The probe now runs `cat /tmp/missing`, a file that never
exists, so the new pod never becomes ready. The `0.x` range selects 0.2.0, and
helm-controller starts the upgrade. Helm waits 45 seconds and gives up. Flux
retries once, because `upgrade.remediation.retries` is 1. Both attempts fail,
and Flux rolls back to the last good release.

Read the conditions on the HelmRelease:

```bash
kubectl -n p07-06-flux get helmrelease demo -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' | cut -c1-230
```

<!-- gate: output -->
```text
Stalled=True RetriesExceeded: Failed to upgrade after 2 attempt(s)
Ready=False RollbackSucceeded: Helm rollback to previous release p07-06-helm/demo.v3 with chart demo 0.1.0 succeeded
Drifted=False NoDriftDetected: No drift detected against the cluster state
Released=False UpgradeFailed: Helm upgrade failed for release p07-06-helm/demo with chart demo 0.2.0: timeout waiting for: [Deployment/p07-06-helm/demo status: 'InProgress']
Remediated=True RollbackSucceeded: Helm rollback to previous release p07-06-helm/demo.v3 with chart demo 0.1.0 succeeded
```

Read the conditions in this order.

- `Released=False` with reason `UpgradeFailed` says the 0.2.0 upgrade did not
  finish. The message names the Deployment that stayed `InProgress` until
  the 45 second timeout.
- `Remediated=True` with reason `RollbackSucceeded` says Flux rolled back to
  the previous release, `demo.v3`, which carries chart 0.1.0.
- `Stalled=True` with reason `RetriesExceeded` says Flux stopped trying the
  0.2.0 chart. The message says "2 attempt(s)": the first attempt plus the one
  retry.
- `Ready=False` is the state of the HelmRelease as a whole. It stays false
  until a later upgrade succeeds.

Helm keeps a Secret for each release revision. List them with the Deployment:

```bash
kubectl -n p07-06-helm get secrets -l owner=helm,name=demo -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.labels.status}{"\n"}{end}'; kubectl -n p07-06-helm get deploy demo
```

<!-- gate: output -->
```text
sh.helm.release.v1.demo.v1 superseded
sh.helm.release.v1.demo.v2 failed
sh.helm.release.v1.demo.v3 superseded
sh.helm.release.v1.demo.v4 failed
sh.helm.release.v1.demo.v5 deployed
NAME   READY   UP-TO-DATE   AVAILABLE   AGE
demo   1/1     1            1           4m18s
```

There are five release Secrets, one for each revision Helm wrote. A rollback
is a new revision, not a step backwards.

- `v1` is the install of 0.1.0, and `superseded`.
- `v2` is the first attempt at 0.2.0, and `failed`.
- `v3` is the rollback after it, a copy of the 0.1.0 release. The retry
  superseded it.
- `v4` is the retry, and `failed`.
- `v5` is the second rollback, to `v3`'s content, and `deployed`. That is why
  the condition names `demo.v3` as the release it rolled back to.

The Deployment stayed `AVAILABLE` with one replica throughout, now on 0.1.0.
The new pod never became ready, so the old one was never replaced.

With no `retries` set, a failed upgrade is not retried and not rolled back
([HelmRelease reference][hr]). `remediateLastFailure` turns on only when
retries are above 0, as it is here, and it is what makes the last failed
attempt roll back too.

#### 11. The fix moves forward

Chart 0.2.1 sets `readyFile` back to `/tmp/ready`. The script pushes it the
same way, and the `0.x` range picks it up. Wait for the release, then check
it:

```bash
flux get helmreleases -n p07-06-flux; kubectl -n p07-06-helm get deploy demo
```

<!-- gate: output -->
```text
NAME    REVISION    SUSPENDED   READY   MESSAGE                                                                      
demo    0.2.1       False       True    Helm upgrade succeeded for release p07-06-helm/demo.v6 with chart demo 0.2.1
NAME   READY   UP-TO-DATE   AVAILABLE   AGE
demo   1/1     1            1           5m7s
```

The release is `Ready` again on chart 0.2.1, and revision `v6` is the new
release. A `Stalled` release does not stay stalled. Flux stopped retrying
chart 0.2.0 when the retries ran out, but chart 0.2.1 is a new desired state,
and helm-controller reconciles it. That is why the upgrade ran at all.

#### 12. Gitea as a Git source and a SOPS secret

Until now the manifests came from a registry. This step moves them into Git and
keeps one Secret in Git, encrypted. The Git server is Gitea 28.5.0, the
rootless image, which runs as user 1000. The lab runs it as the plain
Deployment from step 2 (see the note on the chart there).

Over a port-forward, the script creates an admin account with
`gitea admin user create`, using a password it generates with `openssl rand`,
and a repository `fleet` through the API. The repository holds two
directories. `auto/` holds a Deployment, `ticker`, which step 13 uses.
`secrets/` holds one Secret, `db-credentials`, with a random hex string as its
`stringData.password`.

SOPS encrypts the Secret before it is committed. The key pair comes from
`age-keygen`, with age v1.4.0 in this lab. The public recipient goes into the
`--age` flag, and the private key goes into the cluster later in this step.
The `--encrypted-regex` limits encryption to the values under `data` and
`stringData`, so the rest of the file stays readable:

```bash
sops --encrypt --age "$AGE_PUB" --encrypted-regex '^(data|stringData)$' --in-place secrets/db.yaml; grep -vE '^ {12}[A-Za-z0-9+/=]{20,}$' secrets/db.yaml | cut -c1-84
```

The `grep` drops the long base64 lines and `cut` trims the rest to 84
columns, so the output below is a view of the file, not the whole file.

<!-- gate: output -->
```text
apiVersion: v1
kind: Secret
metadata:
    name: db-credentials
    namespace: p07-06-auto
stringData:
    password: ENC[AES256_GCM,data:OARFzvimZ2eK41NcowRgBA==,iv:mk+stvfuyqJ1QalrkYBC2j
sops:
    age:
        - enc: |
            -----BEGIN AGE ENCRYPTED FILE-----
            /cd+Mpg5FSpTzUI=
            -----END AGE ENCRYPTED FILE-----
          recipient: age1pq1z7fumyemrf7ntgmmesecxu4x3umk26syxg7qkp4dav5g2zc0tmyzyhvp
    encrypted_regex: ^(data|stringData)$
    lastmodified: "2026-12-18T15:49:01Z"
    mac: ENC[AES256_GCM,data:x6VlqisLUZ84aCTQfz2fjbleCHbeA77DmwbmST3xFLtxyjuEKNgGZMl
    version: 3.13.3
```

Read what the file shows. The `apiVersion`, `kind`, `metadata` and the key
name stay in plain text. The `password` value is `ENC[AES256_GCM,...]`. The
`sops` block records the recipient, the regular expression, the time of the
last change, a message authentication code and the SOPS version. The
recipient starts `age1pq1`: age v1.4.0 generated a post-quantum recipient.
That is all this chapter claims about it.

The private key goes into a Secret that the Kustomization reads. The key name
must end in `.agekey`. The Gitea login goes into a second Secret for the
GitRepository. Both are created by command, so no key or password sits in a
manifest. The lab uses the generated admin password. A real setup uses a
token that can read the one repository and nothing else:

```bash
kubectl -n p07-06-flux create secret generic gitea-auth --from-literal=username=lab-admin --from-literal=password="$GP"
kubectl -n p07-06-flux create secret generic sops-age --from-file=age.agekey=age.agekey
```

The `fleet` GitRepository reads the repository over HTTP with basic auth.
source-controller allows credentials over HTTP at v1.10.3, in its
[GitRepository controller][gitrepo-ctl], which is why the in-cluster Gitea
works. Use HTTPS for any Git server outside the lab. The two Kustomizations
read the repository. `secrets` decrypts with the age key. `auto` applies the
`ticker` Deployment, waits for it, and is the one image automation edits:

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: fleet
  namespace: p07-06-flux
spec:
  interval: 10m
  url: http://gitea.p07-06-git.svc.cluster.local:3000/lab-admin/fleet.git
  ref:
    branch: main
  secretRef:
    name: gitea-auth
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: secrets
  namespace: p07-06-flux
spec:
  interval: 5m
  serviceAccountName: kustomize-controller
  sourceRef:
    kind: GitRepository
    name: fleet
  path: ./secrets
  prune: true
  decryption:
    provider: sops
    secretRef:
      name: sops-age
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: auto
  namespace: p07-06-flux
spec:
  interval: 5m
  timeout: 2m
  serviceAccountName: kustomize-controller
  sourceRef:
    kind: GitRepository
    name: fleet
  path: ./auto
  targetNamespace: p07-06-auto
  prune: true
  wait: true
```

Check that the source and both Kustomizations are ready:

```bash
flux get sources git -n p07-06-flux; flux get kustomizations secrets auto -n p07-06-flux
```

<!-- gate: output -->
```text
NAME    REVISION            SUSPENDED   READY   MESSAGE                                           
fleet   main@sha1:4ad0e1c4  False       True    stored artifact for revision 'main@sha1:4ad0e1c4'
NAME    REVISION            SUSPENDED   READY   MESSAGE                              
secrets main@sha1:4ad0e1c4  False       True    Applied revision: main@sha1:4ad0e1c4
auto    main@sha1:4ad0e1c4  False       True    Applied revision: main@sha1:4ad0e1c4
```

Now check the two claims of this step: that Git holds only ciphertext, and
that the cluster holds the same value. The check compares the plaintext in
`db.plain.yaml`, a file the lab keeps outside the repository, with both places:

```bash
echo "stored in Git, ciphertext:  $(grep -c 'ENC\[' fleet/secrets/db.yaml) encrypted line(s); plaintext found: $(grep -c "$(awk -F'"' '/password/ {print $2}' db.plain.yaml)" fleet/secrets/db.yaml)"; echo "in the cluster, same value: $([ "$(kubectl -n p07-06-auto get secret db-credentials -o jsonpath='{.data.password}' | base64 -d)" = "$(awk -F'"' '/password/ {print $2}' db.plain.yaml)" ] && echo yes || echo no)"
```

<!-- gate: output -->
```text
stored in Git, ciphertext:  2 encrypted line(s); plaintext found: 0
in the cluster, same value: yes
```

The two encrypted lines are the `password` value and the `mac`. No plaintext
match is in Git. The decrypted Secret in the cluster has the same value as
the plaintext file.

SOPS hides the values under `data` and `stringData`, and nothing else. It does
not hide these things.

- The names of the resource, its namespace, its labels and its key names.
  Someone who reads the repository sees what each secret is for and where it
  goes.
- The public recipient and the time of the last change. Git history shows
  when a value changed, even when it does not show the value.
- The private key. It sits in the `sops-age` Secret in the cluster, so anyone
  who can read Secrets in `p07-06-flux` can decrypt every file the
  Kustomization reads. Limit that with RBAC, as
  [05.04](../05-security/04-secrets-and-cluster-hardening.md) teaches.

For how secrets reach a cluster from an external store, see
[11.11](../11-advanced-production-patterns/11-secret-delivery-patterns.md).
That chapter says its lab did not run Flux. This step is the Flux run of the
SOPS part of that pattern.

#### 13. Image automation commits a tag and a digest

Image automation runs three objects. An `ImageRepository` scans a registry for
tags. An `ImagePolicy` picks one tag by its rules. An
`ImageUpdateAutomation` writes the chosen image into a file in Git and pushes
the commit.

The repository is Docker Hub's `busybox`, scanned anonymously, so a busy
cluster can meet Docker Hub's rate limits. The scan found 219 tags. The
ImageRepository and the ImagePolicy are both in the Flux namespace:

```yaml
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImageRepository
metadata:
  name: busybox
  namespace: p07-06-flux
spec:
  image: docker.io/library/busybox
  interval: 1m
---
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImagePolicy
metadata:
  name: busybox
  namespace: p07-06-flux
spec:
  imageRepositoryRef:
    name: busybox
  filterTags:
    pattern: '^1\.36\.[0-9]+$'
  policy:
    semver:
      range: ">=1.36.0 <1.37.0"
  digestReflectionPolicy: IfNotPresent
```

The policy takes the 1.36 line only. The `filterTags` pattern drops every
other tag, and the semver range keeps the newest tag inside it.
`digestReflectionPolicy: IfNotPresent` makes the policy report the digest, so
the whole-image marker below writes the tag and the digest together. With the
default `Never` it would write only the tag.

The ImageUpdateAutomation writes to the `fleet` repository, on `main`, and
only under `./auto`. The commit message holds the Go template
`{{ .Changed.Summary }}`. The gates read a block with that syntax as Helm
text, so the chapter shows the object's `spec` and not the whole manifest.
The object is `image.toolkit.fluxcd.io/v1`, named `fleet`, in `p07-06-flux`,
and the script holds all of it:

```yaml
spec:
  interval: 1m
  sourceRef:
    kind: GitRepository
    name: fleet
  git:
    checkout:
      ref:
        branch: main
    commit:
      author:
        name: fluxbot
        email: fluxbot@localhost
      messageTemplate: |
        fleet: image update

        {{ .Changed.Summary }}
    push:
      branch: main
  update:
    path: ./auto
    strategy: Setters
```

The Deployment that Flux updates is `ticker`, in the `auto` directory of the
repository, applied by the `auto` Kustomization. It starts on busybox 1.36.0,
pinned by digest. The comment on the image line is the marker. It names the
ImagePolicy, `p07-06-flux:busybox`, and the automation rewrites the whole
reference, tag and digest, when the policy moves:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ticker
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ticker
  template:
    metadata:
      labels:
        app: ticker
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: ticker
          image: docker.io/library/busybox:1.36.0@sha256:9e2bbca079387d7965c3a9cee6d0c53f4f4e63ff7637877a83c4c05f2a666112 # {"$imagepolicy": "p07-06-flux:busybox"}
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
              memory: 32Mi
```

Read the policy's result, then the scan:

```bash
kubectl -n p07-06-flux get imagepolicy busybox -o jsonpath='{.status.latestRef.tag} {.status.latestRef.digest}{"\n"}'; kubectl -n p07-06-flux get imagerepository busybox -o jsonpath='{.status.lastScanResult.tagCount} tags scanned{"\n"}'
```

<!-- gate: output -->
```text
1.36.1 sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
219 tags scanned
```

The policy chose 1.36.1 and its digest. Next, pull the commit that the
automation pushed, and read the author, the message and the image line:

```bash
git -C fleet pull -q --rebase origin main 2>&1 | tail -1; git -C fleet log -1 --format='author: %an%n%B'; git -C fleet diff HEAD~1 -- auto/deployment.yaml | grep '^[-+] .*image:'
```

<!-- gate: output -->
```text
author: fluxbot
fleet: image update

docker.io/library/busybox:1.36.0@sha256:9e2bbca079387d7965c3a9cee6d0c53f4f4e63ff7637877a83c4c05f2a666112 -> docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
-          image: docker.io/library/busybox:1.36.0@sha256:9e2bbca079387d7965c3a9cee6d0c53f4f4e63ff7637877a83c4c05f2a666112 # {"$imagepolicy": "p07-06-flux:busybox"}
+          image: docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # {"$imagepolicy": "p07-06-flux:busybox"}
```

The tag and the digest both moved in one line. The tag is what a reader
sees, and the digest pins the exact image bytes. The author is `fluxbot`,
and the commit message lists the change that the template built. The
GitRepository interval is 10 minutes, so the script runs `flux reconcile
source git fleet` here to fetch the commit at once. If you run the steps by
hand, expect to wait up to 10 minutes for that fetch. Flux then applied the
commit, and the Deployment rolled to the new image:

```bash
kubectl -n p07-06-auto get deploy ticker -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

<!-- gate: output -->
```text
docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

The write path needs care. The automation pushes with the credentials of the
`fleet` GitRepository, so the Secret `gitea-auth` is a write credential. Scope
it to the `fleet` repository only. A token that can push to every repository
turns one compromised image update into a change to all of them. The lab did
not do this: `gitea-auth` holds the Gitea admin password, which is acceptable
only because Gitea is a throwaway server in the cluster.

The lab pushed straight to `main`. A stricter setup pushes to a separate
branch for review before it merges. The [ImageUpdateAutomation
reference][iua-ref] documents `push.branch`, and the lab did not run that
setup. The two image controllers are optional components that `flux install`
does not add by default, and the [image update guide][iu-guide] shows how to
turn them on.

### Part C: notifications, tenants and the lockdown

This part covers three things a platform team needs once Flux runs: an
alert when a reconcile finishes, a way to make Flux pull now instead of
waiting for the interval, and a tenant that runs under an account of its
own. The last step shows what the lockdown refuses. The controller flags
set in the install are what make those refusals hold.

#### 14. Provider, Alert and Receiver

The notification controller does two jobs here. An Alert sends events from
other Flux objects to a Provider. A Receiver accepts an HTTP call and asks
Flux to reconcile a named source right away.

The Provider sends events to a sink inside the cluster. The sink is a small
HTTP service the lab runs in namespace `p07-06-notify`. It writes each
event it receives to a log file. The sink is script-only: its manifests and
its CGI script are in the lab script, and this chapter shows its output
only.

Apply the Provider and the Alert first. Both are
`notification.toolkit.fluxcd.io/v1`.

```yaml
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Provider
metadata:
  name: sink
  namespace: p07-06-flux
spec:
  type: generic
  address: "http://sink.p07-06-notify.svc.cluster.local:8080/cgi-bin/sink"
---
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Alert
metadata:
  name: lab
  namespace: p07-06-flux
spec:
  providerRef:
    name: sink
  eventSeverity: info
  eventSources:
    - kind: Kustomization
      name: "*"
    - kind: GitRepository
      name: "*"
```

The Alert watches every Kustomization and every GitRepository in the
namespace, because both names are `"*"`. `eventSeverity: info` sends the
routine events too.

The Receiver needs a token. The script generates one with `openssl rand -hex
16`, puts it in a Secret and points the Receiver at that Secret. Do not reuse
a token, and do not commit it to Git:

```bash
kubectl -n p07-06-flux create secret generic receiver-token --from-literal=token="$(openssl rand -hex 16)"
```

```yaml
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Receiver
metadata:
  name: gitea
  namespace: p07-06-flux
spec:
  type: generic
  secretRef:
    name: receiver-token
  resources:
    - kind: GitRepository
      name: fleet
```

The Receiver's URL is not something you write. Flux computes it and puts it in
`status.webhookPath`. Read it from the object, then send a POST to that path.
The lab reaches the Receiver through the Service `webhook-receiver`, which
listens on port 80 and forwards to port 9292 of notification-controller. The
`allow-webhooks` NetworkPolicy that `flux install` ships opens that port to
every namespace ([install manifest][inst]).

The Provider and Receiver `type` fields take more values than `generic`: the
Provider enum includes `slack`, `gitea`, `github` and `alertmanager`, and the
Receiver enum includes `github`, `gitlab`, `harbor`, `quay` and `dockerhub`
([CRD schemas][crd]). The lab runs `generic` for both, and no other type, so
the chapter shows no output for them.

Now the test. The script commits a ConfigMap, `auto/note.yaml`, to the `fleet`
repository in Gitea, and does not wait for the GitRepository to poll. The
GitRepository has an interval of 10 minutes. The lab records the revision,
posts to the Receiver, waits 8 seconds and records the revision again.

```bash
flux get sources git -n p07-06-flux | tail -1 | awk '{print "before the webhook: revision", $2}'; curl -s -o /dev/null -w 'webhook answered HTTP %{http_code}\n' -X POST http://localhost:$PF_HOOK$(kubectl -n p07-06-flux get receiver gitea -o jsonpath='{.status.webhookPath}'); sleep 8; flux get sources git -n p07-06-flux | tail -1 | awk '{print "after the webhook:  revision", $2}'
```

`$PF_HOOK` is the local port, 9392, that the script forwards to the Service
`webhook-receiver`.

<!-- gate: output -->

```text
before the webhook: revision main@sha1:f068275a
webhook answered HTTP 200
after the webhook:  revision main@sha1:c45127bb
```

The revision moved from `main@sha1:f068275a` to `main@sha1:c45127bb`
within the 8 seconds. The interval is 10m, so the GitRepository did not
poll on its own schedule. The Receiver's HTTP 200 caused the pull.

The new revision makes the `auto` Kustomization apply the file at once. Check
the ConfigMap, and the events that reached the sink:

```bash
kubectl -n p07-06-auto get cm note; kubectl -n p07-06-notify exec deploy/sink -- cat /tmp/events.log | jq -r 'select(.involvedObject.kind=="Kustomization") | [.involvedObject.name, .reason, (.message | .[0:70])] | @tsv' | sort | uniq | head -6
```

<!-- gate: output -->

```text
NAME   DATA   AGE
note   1      8s
auto    Progressing ConfigMap/p07-06-auto/note created
auto    Progressing Health check passed in 36.585279ms
auto    Progressing Health check passed in 5.027439619s
auto    ReconciliationSucceeded Reconciliation finished in 219.040021ms, next run in 5m0s
auto    ReconciliationSucceeded Reconciliation finished in 5.188545004s, next run in 5m0s
secrets ReconciliationSucceeded Reconciliation finished in 262.259374ms, next run in 5m0s
```

The ConfigMap `note` exists. The sink received a `Progressing` event for
`ConfigMap/p07-06-auto/note created` and `ReconciliationSucceeded` events for
the Kustomizations. An Alert is how a team learns that a reconcile happened
or failed without watching the cluster. The lab sends to a sink in the
cluster. Chat and commit-status Providers need an external service, and the
lab did not run one.

#### 15. A tenant under its own ServiceAccount

A tenant is a namespace, an account and a set of permissions that belong to
one team. `flux create tenant` builds the account and the permissions, and
with `--with-namespace` and without `--skip-namespace` it can create the
namespace too. The lab creates its namespaces itself, so it passes
`--skip-namespace`. The `--export` flag prints the objects without applying
them, so you can read them first.

```bash
flux create tenant tenant-a --with-namespace=p07-06-tenant-a --skip-namespace --export
```

<!-- gate: output -->

```text
---
apiVersion: v1
kind: ServiceAccount
metadata:
  labels:
    toolkit.fluxcd.io/tenant: tenant-a
  name: tenant-a
  namespace: p07-06-tenant-a
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  labels:
    toolkit.fluxcd.io/tenant: tenant-a
  name: tenant-a-reconciler
  namespace: p07-06-tenant-a
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- apiGroup: rbac.authorization.k8s.io
  kind: User
  name: gotk:p07-06-tenant-a:reconciler
- kind: ServiceAccount
  name: tenant-a
  namespace: p07-06-tenant-a
```

Read the RoleBinding closely. Its `roleRef` points at the ClusterRole
`cluster-admin`, but the binding is a RoleBinding in `p07-06-tenant-a`, and a
RoleBinding grants only inside its own namespace. The tenant gets every verb on
every namespaced resource in its own namespace and nothing outside it. The
subjects are the ServiceAccount `tenant-a` and a user named `gotk:...`.
Flux impersonates the ServiceAccount when it applies the tenant's
Kustomization, so the ServiceAccount is the identity that matters.

`--export` only prints. The script applies that same output by piping it to
`kubectl apply`, and the later steps need the ServiceAccount and the
RoleBinding it creates:

```bash
flux create tenant tenant-a --with-namespace=p07-06-tenant-a --skip-namespace --export | kubectl apply -f -
```

The generated binding is broad. For a real tenant, replace the `cluster-admin`
reference with a Role that names only the verbs and resources the tenant's
workloads need. [05.01](../05-security/01-authn-authz-rbac.md) covers the RBAC
this relies on.

The script pushes a directory `t` as the artifact `tenant-a:1.0.0`. It holds
two subdirectories: `ok`, with one ConfigMap in the tenant's own namespace,
and `escape`, with one ConfigMap in another tenant's namespace, which step 16
uses. The layout and the push are:

```bash
mkdir -p t/ok t/escape
# t/ok/cm.yaml:     ConfigMap tenant-a-config in p07-06-tenant-a
# t/escape/cm.yaml: ConfigMap not-yours in p07-06-tenant-b
flux push artifact oci://localhost:$PF_REG/tenant-a:1.0.0 --path=t --insecure-registry \
  --source=lab-script --revision="1.0.0@sha1:$(tarsha t)"
```

The two ConfigMap files are written by `cat` heredocs in step 15 of
the script, and `tarsha` is the script's function that hashes a directory.
The tenant's OCIRepository points at that artifact. Three things in this step are lab shortcuts, not a pattern to copy.
The tenant artifact is not signed, and its source has no `verify`, where the
platform artifact in step 4 is signed and verified. The source sets
`insecure: true` because the lab registry serves plain HTTP. The tenant's
account is bound to `cluster-admin` inside its namespace. A real tenant source
verifies a signature with a `cosign-pub` Secret in the tenant's own namespace,
reads from a registry over TLS, and has a narrower Role. The `ok`
Kustomization reconciles under the tenant's account:

```yaml
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: tenant-a
  namespace: p07-06-tenant-a
spec:
  interval: 5m
  url: oci://registry.p07-06-registry.svc.cluster.local:5000/tenant-a
  insecure: true
  ref:
    tag: 1.0.0
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: ok
  namespace: p07-06-tenant-a
spec:
  interval: 5m
  retryInterval: 30s
  serviceAccountName: tenant-a
  sourceRef:
    kind: OCIRepository
    name: tenant-a
  path: ./ok
  prune: true
```

The ConfigMap in the artifact is `tenant-a-config`, in the tenant's own
namespace.

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: tenant-a-config
  namespace: p07-06-tenant-a
data:
  owner: tenant-a
```

The Kustomization sets `serviceAccountName: tenant-a`. Flux applies the
ConfigMap as that ServiceAccount, so every write is checked against the
tenant's RBAC, not against the rights of kustomize-controller.

```bash
kubectl -n p07-06-tenant-a get cm tenant-a-config
```

<!-- gate: output -->

```text
NAME              DATA   AGE
tenant-a-config   1      2s
```

The `ok` Kustomization applies the ConfigMap, and the tenant's own account
has the rights to do it.

#### 16. Deliberate: what the lockdown refuses

This step is deliberate. The lab gives the tenant three Kustomizations that it
must not be able to apply. Each one should fail, and the failure is the control
working. The first reaches into another tenant's namespace. The second names a
source in the platform's namespace. The third names no ServiceAccount.

```yaml
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: escape
  namespace: p07-06-tenant-a
spec:
  interval: 5m
  retryInterval: 30s
  serviceAccountName: tenant-a
  sourceRef:
    kind: OCIRepository
    name: tenant-a
  path: ./escape
  prune: true
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: platform-source
  namespace: p07-06-tenant-a
spec:
  interval: 5m
  retryInterval: 30s
  serviceAccountName: tenant-a
  sourceRef:
    kind: OCIRepository
    name: app-config
    namespace: p07-06-flux
  path: ./base
  prune: true
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: no-account
  namespace: p07-06-tenant-a
spec:
  interval: 5m
  retryInterval: 30s
  sourceRef:
    kind: OCIRepository
    name: tenant-a
  path: ./ok
  prune: true
```

The `escape` directory of the artifact holds a ConfigMap, `not-yours`, in
namespace `p07-06-tenant-b`, with `owner: tenant-a` in its data.

The lab reads each Kustomization's Ready condition, then checks that the
ConfigMap in tenant-b does not exist.

```bash
for k in escape platform-source no-account; do echo "-- $k"; kubectl -n p07-06-tenant-a get kustomization $k -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' | cut -c1-260; echo; done; kubectl -n p07-06-tenant-b get cm not-yours 2>&1
```

<!-- gate: output -->

```text
-- escape
ConfigMap/p07-06-tenant-b/not-yours dry-run failed (Forbidden): configmaps "not-yours" is forbidden: User "system:serviceaccount:p07-06-tenant-a:tenant-a" cannot patch resource "configmaps" in API group "" in the namespace "p07-06-tenant-b"

-- platform-source
can't access 'OCIRepository/p07-06-flux/app-config', cross-namespace references have been blocked

-- no-account
ConfigMap/p07-06-tenant-a/tenant-a-config dry-run failed (Forbidden): configmaps "tenant-a-config" is forbidden: User "system:serviceaccount:p07-06-tenant-a:default" cannot patch resource "configmaps" in API group "" in the namespace "p07-06-tenant-a"

Error from server (NotFound): configmaps "not-yours" not found
```

The three refusals come from different controls.

- **Escape** is an RBAC refusal. The Kustomization runs as `tenant-a`, which
  may patch ConfigMaps in its own namespace and has no rights in
  `p07-06-tenant-b`. The message names the account, and the dry run fails
  before anything is written.
- **Platform source** is refused by `--no-cross-namespace-refs=true`. The
  message names the object the Kustomization tried to name, and nothing is
  applied.
- **No account** is an RBAC refusal too, for a different account. The
  Kustomization names no `serviceAccountName`, so
  `--default-service-account=default` makes it run as `default` in the
  tenant's namespace, which has no RoleBinding. It fails for lack of rights
  instead of running with kustomize-controller's.

The last line, `Error from server (NotFound)`, confirms that the ConfigMap in
tenant-b was never created.

Why this matters on a shared cluster. Without `--default-service-account`, a
Kustomization with no `serviceAccountName` applies with
kustomize-controller's own identity, and the install binds that identity to
`cluster-admin`. Any tenant who can write a Kustomization would then change
anything in the cluster. The HelmRelease reference says the same of a
HelmRelease with no `serviceAccountName` ([HelmRelease reference][hr]). The
lab ran the secure form only, with both flags set, so it did not show that
failure. [Kustomization reference][ks] covers the field.

`--no-remote-bases=true` on kustomize-controller is the third flag in the
multitenancy guide. It refuses a Kustomize overlay that names a remote base.
The lab did not run it, and "Cited, not run" lists it.

Pod Security still caps what a tenant can deploy. A namespace labelled
`restricted` refuses a Pod that does not meet the baseline, whoever applies
it, and the tenant's RBAC does not lift that. The rules are in
[Part 05 ch.02](../05-security/02-pod-security.md).

#### 17. The footprint

The footprint is the memory the node container uses, the count of Running
pods and the memory pressure the kernel reports. The script reads the node's
memory before it installs Flux, and a sampler records it every 10 seconds
while the lab runs.

```bash
docker stats --no-stream --format 'node container: {{.MemUsage}} ({{.MemPerc}} of the engine memory)' "$NODE"; kubectl get pods -A --no-headers | grep -c ' Running '
```

<!-- gate: output -->

```text
node container: 1.064GiB / 15.61GiB (6.82% of the engine memory)
22
```

<!-- gate: output -->

```text
node memory before Flux and the lab: 528 MiB; peak sampled during the lab: 1105 MiB; difference: 577 MiB
```

The node container used 528 MiB before Flux and the lab. The sampled peak was
1105 MiB, which is 577 MiB above that base, and 22 pods were Running at the
end. Run 1 measured 529 MiB, 1104 MiB and 575 MiB, and run 2 measured 519 MiB,
1104 MiB and 585 MiB. These figures include the
registry, Gitea and the sink. The pressure stall file below shows whether the
kernel made any task wait for memory:

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->

```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=43
full avg10=0.00 avg60=0.00 avg300=0.00 total=20
```

The file is read on the runner host, which also runs the kind node, so it
covers the whole lab. `total` counts stall time in microseconds, and 43 and 20
are no memory stall to speak of. The lab measured one kind node, in three
runs. It did not measure a production cluster or real workload load, so treat
the numbers as this lab's footprint and not as sizing advice.

#### 18. Cleanup

The script's `teardown` function deletes the Kustomizations and HelmReleases
first, so prune and Helm remove what they applied. It then deletes the Flux
objects, runs `flux uninstall --namespace=p07-06-flux --silent`, which removes
the CRDs and cluster roles, and deletes the nine namespaces. The output shows
the last 25 lines.

```bash
teardown 2>&1 | tail -n 25
```

<!-- gate: output -->

```text
✔ CustomResourceDefinition/alerts.notification.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/buckets.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/externalartifacts.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/gitrepositories.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/helmcharts.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/helmreleases.helm.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/helmrepositories.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/imagepolicies.image.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/imagerepositories.image.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/imageupdateautomations.image.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/kustomizations.kustomize.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/ocirepositories.source.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/providers.notification.toolkit.fluxcd.io deleted 
✔ CustomResourceDefinition/receivers.notification.toolkit.fluxcd.io deleted 
✔ Namespace/p07-06-flux deleted 
✔ uninstall finished
namespace "p07-06-flux" deleted
namespace "p07-06-registry" deleted
namespace "p07-06-git" deleted
namespace "p07-06-notify" deleted
namespace "p07-06-app" deleted
namespace "p07-06-helm" deleted
namespace "p07-06-auto" deleted
namespace "p07-06-tenant-a" deleted
namespace "p07-06-tenant-b" deleted
```

Then count what is left. Each count should be zero: lab namespaces, Flux
CRDs, and Flux or gotk ClusterRoles and ClusterRoleBindings.

```bash
kubectl get ns | grep -c p07-06; kubectl get crd | grep -c fluxcd; kubectl get clusterrole,clusterrolebinding | grep -c -E "flux|gotk"
```

<!-- gate: output -->

```text
0
No resources found
0
0
```

The three counts are the zeros that matter: no lab namespace, no Flux CRD and
no Flux or gotk cluster role remain. The `No resources found` line is
kubectl's message from the CRD query, which had no CRDs left to list.

## Flux beside Argo CD

Flux and Argo CD both keep a cluster matching a source: a Git repository, an
OCI artifact or a Helm chart. [07.04][s1] teaches Argo CD in full. This
section puts the two side by side, so you can see where the choice matters for
your clusters and your teams.

### Decision table

The table has no winner. Each row is a question you have to answer for your
own setup. A cell that says "Not compared here" means this chapter does not
cover that side. Check the upstream docs before you decide on that point.

| Question | Flux | Argo CD |
|---|---|---|
| UI | Flux ships no UI. Its [FAQ][s2] lists third-party UIs. | The API server exposes the API that the Web UI and the CLI use ([architecture][s3]); [07.04][s5] covers it. |
| Multi-cluster | One Flux per cluster, or a Kustomization with `spec.kubeConfig.secretRef`, or `configMapRef`, the secret-less option the reference recommends, that applies, health-checks, prunes and deletes in another cluster ([remote clusters][s4]). | Registered clusters and ApplicationSet, taught in [07.04][s5] and [11.06][s6]. |
| Tenancy | Namespaces, a ServiceAccount that each reconcile impersonates, and two controller flags: `--no-cross-namespace-refs=true` and `--default-service-account=default` ([multitenancy][s7]). | AppProject, taught in [07.04][s8]. |
| OCI-first sources | `OCIRepository` and `HelmRepository` with `type: oci` are v1 APIs. `OCIRepository` has `spec.verify`, which checks a cosign or notation signature ([OCIRepository][s9]). | Accepts OCI sources: a single layer of type `application/vnd.oci.image.layer.v1.tar+gzip`, or a Helm chart ([OCI support][s10]). |
| Helm | helm-controller runs Helm install, upgrade and rollback, and keeps each release in Secrets. The lab output is under [One reconcile](#one-reconcile-step-by-step). | Renders a chart with `helm template` and applies the output, so Argo CD owns the lifecycle and no Helm release Secrets exist. Helm hooks are mapped onto Argo CD hooks, which is annotation compatibility and not a guarantee of the same semantics ([Helm docs][s25]; hooks in [07.04][s5] section 8). |
| Commit signature checks | `GitRepository` has `spec.verify` in the CRD schema ([CRD schemas][s11]). The lab did not run it. | GnuPG verification, covered in [07.04][s12] step 6a. |
| Image automation | Built in, through image-reflector-controller and image-automation-controller. Neither is installed by default; add `--components-extra` ([image update guide][s13]). | Not compared here. |

Read the table against your constraints, not by counting the rows. A team that
needs a console for application owners weighs the UI row first. A team with
one cluster may never need the multi-cluster row.

### What neither tool does

Neither tool decides what gets promoted, how traffic moves during a rollout,
or what the API server admits. Those controls sit beside GitOps, and each has
its own chapter:

- Promotion policy, which decides what moves from one environment to the next,
  is in [15.04][s14].
- Progressive delivery, which shifts traffic in steps, is in
  [07.05][s15].
- Admission policy, which refuses objects before they are stored, is in
  [05.07][s16].

A signature check tells you who signed an artifact. It does not tell you the
artifact is safe to run. Keep the admission policy in place when every
artifact is signed.

## How it works under the hood

Everything here comes from the lab output above or from a cited upstream page.
Where neither says, the section says nothing.

### One reconcile, step by step

Follow one change from an artifact to a running Pod, with the lab step that
shows each hop.

1. **Fetch.** source-controller asks the registry for the newest version the
   OCIRepository's `ref` allows, every `interval`. It stores the result as a
   tarball artifact and names it by revision, `<tag>@sha256:<digest>` (the
   `1.0.0@sha256:d3c0df71` in step 5, per the [OCIRepository reference][s17]).
   v2.10.2 also verifies the digest of every layer after it extracts the
   artifact ([release notes][s18]).
2. **Verify.** With `spec.verify` set, the check happens before the artifact is
   stored, and the result is the `SourceVerified` condition. A failed check
   leaves the previous artifact in the status (step 8).
3. **Wait.** A Kustomization with `dependsOn` holds until the Kustomizations it
   names are ready, and says which one is missing (step 5).
4. **Apply.** kustomize-controller builds the path with kustomize and applies
   the result with server-side apply, as the account in `serviceAccountName`.
   `kustomize-controller` is the field manager `managedFields` shows
   in step 6.
5. **Correct and prune.** On each reconcile a server-side apply dry run finds
   drift ([Kustomization reference][s19]), and the controller applies the
   artifact's value again (step 6). It keeps an inventory of what it applied in
   the Kustomization's status, and prune deletes an object that a newer
   revision no longer renders (step 7).
6. **Report.** The result is a set of conditions on the object, and an event
   for notification-controller at the `--events-addr` in the controller's args
   (step 3). An Alert forwards the events it matches (step 14).

A HelmRelease follows the same loop with helm-controller in place of
kustomize-controller. The difference is the store. helm-controller runs Helm's
install, upgrade and rollback, and keeps Helm's own release Secrets in
`storageNamespace`, one for each revision. Step 10 shows five of them, and the
`failed` ones are the attempts that never became ready. Its
`spec.upgrade.remediation` strategy defaults to `rollback`
([HelmRelease reference][s20]). The image controllers sit beside this loop and
write to Git, so the loop applies their commit like any other (step 13, and
the [image update guide][s21]).

### OCI artifact or Git checkout as the unit

A Git source names a commit. An OCI artifact is named by a tag and a digest,
and the revision carries both. A tag can move to a different artifact, but a
digest is a hash of the content, so it cannot. A Git commit is also an
immutable, content-addressed revision. What differs is what the signature and
the promotion attach to. The signature check in step 5 is made against the
artifact's digest, and source-controller checks every layer again after
extraction. The cosign code that reads v3 bundles is in the
`internal/oci/cosign` package of [source-controller v1.10.3][s22].

An artifact is built once and promoted by digest, so the deployed state is
tied to the bytes that were pushed. The signature attaches to that artifact,
and the cluster needs no access to a repository. It also has a cost. It needs
a registry and a push step, which a Git checkout does not. A team whose
changes are already reviewed in Git may reasonably keep Git as its source, and
use a signed artifact only where the supply chain needs one. Chapter
[15.03][8] covers signing.

### Impersonation

Each Kustomization and HelmRelease names a ServiceAccount in
`spec.serviceAccountName`, and the controller impersonates it for the
reconcile. A HelmRelease with none runs as cluster admin unless
`--default-service-account` is set ([HelmRelease reference][s23]). Step 16
shows the messages: the denial names `system:serviceaccount:p07-06-tenant-a:
tenant-a` or `...:default`, which is the account Flux impersonated. The
`flux create tenant` export in step 15 grants its account `cluster-admin`
inside one namespace. Read a generator's RoleBinding before you apply it. The
[multitenancy guide][s24] lists the flags that keep references inside the
tenant's namespace.

## Cited, not run

The lab did not run the following. Each item names the upstream page that
documents it, so you can read what is claimed before you rely on it.

- **The Gitea Helm chart under `restricted`.** The lab runs Gitea as a plain
  Deployment. The chart's `deployment.gitea.securityContext` defaults to `{}`,
  so a restricted install needs values. Source: the chart's
  [values.yaml](https://gitea.com/gitea/helm-gitea/src/branch/main/values.yaml).
- **`flux bootstrap` against a Git host.** The lab applies the output of
  `flux install --export`. Bootstrap is the documented way to install Flux and
  have it sync from a Git repository. Source:
  [installation](https://fluxcd.io/flux/installation/).
- **Keyless cosign verification and Notation.** The lab verified one key
  pair. `spec.verify.matchOIDCIdentity` is for keyless signatures and works
  with the cosign provider only. `provider: notation` takes a trust policy
  and CA certificates in the Secret. Source:
  [OCIRepository](https://fluxcd.io/flux/components/source/ocirepositories/).
- **Commit signature verification on a GitRepository.** `spec.verify` exists
  on the GitRepository kind in the v2.10.2 CRD schemas.
  [07.04](04-gitops-argocd.md) step 6a covers the Argo CD side. Source:
  [GitRepository](https://fluxcd.io/flux/components/source/gitrepositories/).
- **A Git write credential scoped to one repository.** Step 13 pushed with
  the Gitea admin password. A real setup gives image automation a token or
  deploy key that can write to the `fleet` repository only. Source: the
  [ImageUpdateAutomation reference][iua-ref].
- **A signed and verified tenant artifact.** The tenant artifact in step 15 is
  not signed and its source has no `verify`. A tenant source takes the same
  `spec.verify` as step 4, with its own public key Secret in the tenant's
  namespace. Source: the [OCIRepository reference][s9].
- **Image updates pushed to a separate branch for review.** The lab pushes to
  `main`. Source: the [image update guide][iu-guide].
- **Providers that need an external service, and Receivers that are not
  `generic`.** Slack, a Gitea or GitHub commit status and Alertmanager are
  Provider types, and the lab's Provider posts to a sink in the cluster.
  Sources: the type enums in the [v2.10.2 CRD schemas][crd] and the
  [Provider reference][prov].
- **`--no-remote-bases=true` on kustomize-controller.** It refuses a Kustomize
  base fetched from a remote URL. Source: the
  [multitenancy guide][5].
- **The `kustomize.toolkit.fluxcd.io/reconcile: disabled` and `prune: disabled`
  annotations.** The first stops Flux from applying or pruning one object. The
  second keeps one object when prune would delete it. Source: the
  [Kustomization reference][ks].
- **Reconciling into another cluster with `spec.kubeConfig.secretRef`.** The lab
  has one cluster. Source: the
  [remote clusters section][remote].
- **source-watcher and ArtifactGenerator.** source-watcher v2.3.2 is part of the
  v2.10.2 release, and the lab does not install it. Source: the
  [release notes](https://github.com/fluxcd/flux2/releases/tag/v2.10.2).
- **A HelmRelease `chartRef` to an OCIRepository.** The lab uses `spec.chart`
  with a HelmRepository of type `oci`. A HelmRelease takes exactly one of the
  two. Source: the [HelmRelease reference][hr].
- **The lockdown with the flags off.** The chapter shows only the secure form.
  Without `--no-cross-namespace-refs` and `--default-service-account`, the
  controllers' cluster-admin applies. Source: the
  [multitenancy guide][5].

## Production notes

The lab is one kind cluster on one machine. Each callout marks a lab
convenience that changes before this setup carries real traffic, or a control
you still add.

> **In production:** TLS and a real registry. The lab registry speaks plain
> HTTP and the lab sets `insecure: true`. Serve the registry over TLS and drop
> `insecure`. An `OCIRepository` takes `spec.certSecretRef` for client
> certificates or a CA, and `spec.provider` (`generic`, `aws`, `azure` or
> `gcp`) to log in to a cloud registry without a password in Git. Source:
> <https://fluxcd.io/flux/components/source/ocirepositories/>

> **In production:** keep the cosign signing key in a KMS, or sign keyless. The
> Secret named in `spec.verify.secretRef` holds only public keys. The lab's
> throwaway private key sat on the runner and was deleted with it. Chapter
> [15.03](../15-day-to-day-production-ops/03-image-signing-and-provenance.md)
> covers both paths.

> **In production:** set controller resources from your own measurements. The
> lab measured one node over three runs, and the numbers in step 17 are not
> sizing advice. Leader election is on in the args the chapter installs, which
> matters as soon as a controller runs more than one replica.

> **In production:** pin Flux by digest and follow the upgrade procedure. The
> lab pins every controller image as tag plus digest in the image reference.
> The v2.10.2 release notes point to the v2.7+ upgrade procedure for clusters
> coming from Flux v2.6. Source: the [upgrade procedure][upg].

> **In production:** scope the image automation credential to one repository.
> `ImageUpdateAutomation` pushes with the GitRepository's credential, so a
> token that reaches every repository turns one compromised controller into
> write access to all of them.

> **In production:** send alerts to a pager, and narrow the webhook policy.
> The lab's Alert posts to a sink in the cluster. Point an Alert at a
> Provider your on-call system reads. The `allow-webhooks` NetworkPolicy from
> `flux install` admits port 9292 from every namespace, so narrow it to the
> namespaces that send webhooks. Source: the [install manifest][inst].

> **In production:** one Flux per cluster, or a hub. A Flux in each cluster
> keeps a compromise inside that cluster. A hub that reconciles other clusters
> through `spec.kubeConfig.secretRef` holds the credentials for all of them,
> so protect it as the most privileged component in the platform. The
> secret-less `configMapRef` option, which uses workload identity, avoids
> storing those credentials in the hub.

> **In production:** back up the age key. The age private key decrypts every
> SOPS file in Git. Lose it and the Secrets cannot be recovered from Git.
> Leak it and anyone with a clone can read them. See
> [05.04](../05-security/04-secrets-and-cluster-hardening.md).

> **In production:** track Flux releases for Helm fixes. helm-controller embeds
> Helm. The v2.10.2 release updates it to v4.3.3, which fixes
> GHSA-57p9-mwjh-ccg7, GHSA-h9jf-x595-f46h and GHSA-93vf-7wpc-3qjq. The Helm
> CLI the lab used, v3.22.1, is a separate tool. Source: the
> [release notes](https://github.com/fluxcd/flux2/releases/tag/v2.10.2).

> **In production:** keep every namespace at `restricted`. This chapter used no
> exceptions-registry entries: the eight lab namespaces and `p07-06-flux` all
> run at `restricted`. A component that needs a lower level gets an entry with
> a reason and an expiry.

## Quick Reference

The commands below ran in the lab, from the transcript or the script. Names
such as `p07-06-flux` and the registry port are the lab's.

```bash
# Render the install, then check the images it names
flux install --namespace=p07-06-flux --components=source-controller,kustomize-controller,helm-controller,notification-controller --components-extra=image-reflector-controller,image-automation-controller --export > flux.yaml
grep 'image: ghcr.io' flux.yaml | sort
# Apply it through the kustomization.yaml shown below, not flux.yaml alone
kubectl apply -k .

# Push a directory as an artifact, and sign its digest. --insecure-registry
# allows plain HTTP and is for the lab registry only; use TLS in production.
# <hash> is `tar -cf - v1 | shasum | cut -d" " -f1`, the lab's own label.
flux push artifact oci://localhost:5055/app-config:1.0.0 --path=v1 --insecure-registry --source=lab-script --revision="1.0.0@sha1:<hash>" -o json
cosign sign --key cosign.key --use-signing-config=false --tlog-upload=false --yes localhost:5055/app-config@<digest>

# Read the sources and what applies them
flux get sources oci -n p07-06-flux
flux get sources git -n p07-06-flux
flux get kustomizations -n p07-06-flux
flux get helmreleases -n p07-06-flux

# Fetch and apply now, without waiting for the interval
flux reconcile source oci app-config -n p07-06-flux
flux reconcile kustomization app-base -n p07-06-flux

# Print a tenant's namespace objects without applying them
flux create tenant tenant-a --with-namespace=p07-06-tenant-a --skip-namespace --export

# Remove Flux, its CRDs and its cluster roles
flux uninstall --namespace=p07-06-flux --silent
```

The `kustomization.yaml` that the install goes through carries the lockdown
flags and the `restricted` labels, as in step 3. An install without it has no
`--no-cross-namespace-refs` and no `--default-service-account`:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - flux.yaml
patches:
  - target:
      kind: Deployment
      name: "(kustomize-controller|helm-controller|notification-controller|image-reflector-controller|image-automation-controller)"
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --no-cross-namespace-refs=true
  - target:
      kind: Deployment
      name: "(kustomize-controller|helm-controller)"
    patch: |
      - op: add
        path: /spec/template/spec/containers/0/args/-
        value: --default-service-account=default
  - target:
      kind: Namespace
      name: p07-06-flux
    patch: |
      apiVersion: v1
      kind: Namespace
      metadata:
        name: p07-06-flux
        labels:
          pod-security.kubernetes.io/enforce: restricted
          pod-security.kubernetes.io/audit: restricted
          pod-security.kubernetes.io/warn: restricted
```

The skeleton below applies one OCI artifact as one tenant, and shows the
secure form. The namespace carries the `restricted` labels. The ServiceAccount
mounts no token. A Role grants it only what this artifact needs, and the
Kustomization names that account, so it reconciles as the tenant and not as the
controller. The source verifies a cosign signature, and the Kustomization
prunes what it stops rendering and waits for the rollout. The lab did not
run this skeleton, and its objects follow the ones that did. Adjust the Role
to what your artifact contains:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-a
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: tenant-a-reconciler
  namespace: tenant-a
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tenant-a-reconciler
  namespace: tenant-a
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch", "create", "patch", "delete"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "create", "patch", "delete"]
  # read-only, for wait: true; see the note below the block
  - apiGroups: ["apps"]
    resources: ["replicasets"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tenant-a-reconciler
  namespace: tenant-a
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: tenant-a-reconciler
subjects:
  - kind: ServiceAccount
    name: tenant-a-reconciler
    namespace: tenant-a
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: app-config
  namespace: tenant-a
spec:
  interval: 10m
  url: oci://registry.example.com/apps/app-config
  ref:
    tag: "1.1.0"
  verify:
    provider: cosign
    secretRef:
      name: cosign-pub
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: app
  namespace: tenant-a
spec:
  interval: 10m
  path: ./
  prune: true
  wait: true
  timeout: 5m
  serviceAccountName: tenant-a-reconciler
  sourceRef:
    kind: OCIRepository
    name: app-config
```

The two read-only rules at the end of the Role are there for `wait: true`.
From reading kustomize-controller v1.10.3 and the kstatus library it uses,
the health check runs through the impersonated client and reads a
Deployment's generated ReplicaSets and Pods. Without `get`, `list` and
`watch` on them, the check is likely to fail with Forbidden or to report
Unknown until the timeout. This comes from reading the code, not from a run.
The same holds for `healthChecks`: the Role must allow reading what the check
reads.

Checklist for each tenant before it reconciles:

- [ ] The namespace carries the three `restricted` Pod Security labels.
- [ ] The ServiceAccount sets `automountServiceAccountToken: false`, and its
  Role is narrower than `cluster-admin`.
- [ ] Every Kustomization and HelmRelease sets `serviceAccountName`.
- [ ] The source has `verify` with a cosign public key, and no `insecure`.
- [ ] Every controller that takes a source runs with
  `--no-cross-namespace-refs=true`.
- [ ] kustomize-controller and helm-controller run with
  `--default-service-account=default`.
- [ ] Each Kustomization sets `prune`, and either `wait: true` or
  `healthChecks`, but not both.
- [ ] Every workload image is pinned by digest.
- [ ] SOPS files in Git are encrypted, and the age key has a backup.
- [ ] Alerts reach a pager, and the webhook port is narrowed.

## Test your understanding

1. Version 1.2.0 is pushed without a signature. The cluster keeps running
   1.1.0. Why?

    <details><summary>Show answer</summary>

    The OCIRepository verifies with `provider: cosign`. The unsigned
    1.2.0 fails that check, `SourceVerified` reports the failure, and the source
    keeps serving the last artifact that passed. The Kustomizations read the
    source's artifact, so they never see 1.2.0. Step 8 shows `ready=False` and
    `serving=1.1.0`. Source:
    <https://fluxcd.io/flux/components/source/ocirepositories/>

    </details>

2. A Kustomization has no `serviceAccountName`, and kustomize-controller runs
   with `--default-service-account=default`. Whose rights apply?

    <details><summary>Show answer</summary>

    The `default` ServiceAccount in the Kustomization's own
    namespace, which has no permissions. Without the flag, the controller
    applies with its own identity, which is bound to `cluster-admin`. The flag
    makes the missing field fall back to an account with no rights, so the
    Kustomization fails instead of acting with the controller's power. Step 16
    shows that failure. Source:
    <https://fluxcd.io/flux/installation/configuration/multitenancy/>

    </details>

3. Why does `--no-cross-namespace-refs=true` matter on a shared cluster?

    <details><summary>Show answer</summary>

    A tenant can create a Kustomization in its own namespace, and
    that Kustomization can name a source in another namespace. The flag makes
    the controller refuse the reference, so tenants cannot use other tenants'
    sources or subscribe to their events. Every controller that takes a
    reference needs it: the multitenancy page lists kustomize, helm,
    notification and the image controllers. Step 16 shows the refusal. Source:
    <https://fluxcd.io/flux/installation/configuration/multitenancy/>

    </details>

4. A HelmRelease shows `Stalled`, and its retries are used up. What makes it
   move again?

    <details><summary>Show answer</summary>

    A `Stalled` HelmRelease has stopped retrying the input it has.
    Move it by changing the input: a chart version that becomes ready, or a
    changed spec. In the lab, chart 0.2.1 corrected the probe, and the release
    upgraded. Source: <https://fluxcd.io/flux/components/helm/helmreleases/>

    </details>

5. A SOPS-encrypted Secret is committed to Git. What can someone who reads the
   repository learn from the file?

    <details><summary>Show answer</summary>

    They can read the Secret's name and namespace, the key names
    under `stringData`, the age recipient and the file's structure. They cannot
    read the values, because `--encrypted-regex` limits encryption to `data`
    and `stringData`, and SOPS encrypts those values. Anyone who holds the
    matching age private key can decrypt them. Source:
    <https://fluxcd.io/flux/guides/mozilla-sops/>

    </details>

6. What did the lab not measure?

    <details><summary>Show answer</summary>

    One single-node kind cluster, in three runs. The node container's
    memory went from 528 MiB before Flux to a sampled peak of 1105 MiB, a
    difference of 577 MiB in the final run and 575 MiB and 585 MiB in the
    first two. The lab did
    not measure a production cluster, real workload load or several clusters,
    and it did not run the Gitea chart. Treat the numbers as the footprint of
    this lab.

    </details>

7. In step 10 the HelmRelease shows `Stalled=True` and `Remediated=True` at the
   same time. How do the two fit together?

    <details><summary>Show answer</summary>

    `Remediated=True` with `RollbackSucceeded` says Flux rolled the
    release back to the last good revision. `Stalled=True` with
    `RetriesExceeded` says the retries for chart 0.2.0 ran out, so Flux stopped
    trying that input. The release is safe and not progressing, which is why
    step 11 needed a new chart version.

    </details>

## Further reading

- Rosso et al., _Production Kubernetes_, ch.11, Building Platform Services.
  GitOps as the delivery interface of an internal platform.
- [GitOps with Argo CD](04-gitops-argocd.md), the pull model and the Argo CD
  side of the decision table.
- Flux documentation, <https://fluxcd.io/flux/>. The pages this chapter uses:
  - OCIRepository, the source's fields and verification,
    <https://fluxcd.io/flux/components/source/ocirepositories/>
  - Kustomization, tenancy, pruning and health checks,
    <https://fluxcd.io/flux/components/kustomize/kustomizations/>
  - HelmRelease, remediation and drift detection,
    <https://fluxcd.io/flux/components/helm/helmreleases/>
  - Multitenancy flags,
    <https://fluxcd.io/flux/installation/configuration/multitenancy/>
  - SOPS with age, <https://fluxcd.io/flux/guides/mozilla-sops/>
  - Image update, <https://fluxcd.io/flux/guides/image-update/>
  - FAQ, <https://fluxcd.io/flux/faq/>
  - Release v2.10.2,
    <https://github.com/fluxcd/flux2/releases/tag/v2.10.2>

[kust]: https://fluxcd.io/flux/components/kustomize/kustomizations/
[mt]: https://fluxcd.io/flux/installation/configuration/multitenancy/
[inst]: https://github.com/fluxcd/flux2/releases/download/v2.10.2/install.yaml
[c1503]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[c0504]: ../05-security/04-secrets-and-cluster-hardening.md
[c1111]: ../11-advanced-production-patterns/11-secret-delivery-patterns.md
[faq]: https://fluxcd.io/flux/faq/
[1]: ../examples/security-lab/evidence/07-06.txt
[2]: https://github.com/fluxcd/flux2/releases/download/v2.10.2/flux_2.10.2_checksums.txt
[2b]: https://github.com/sigstore/cosign/releases/download/v3.1.7/cosign_checksums.txt
[2c]: https://github.com/getsops/sops/releases/download/v3.13.3/sops-v3.13.3.checksums.txt
[3]: https://github.com/FiloSottile/age/releases/tag/v1.4.0
[4]: https://gitea.com/gitea/helm-gitea/src/branch/main/values.yaml
[5]: https://fluxcd.io/flux/installation/configuration/multitenancy/
[6]: https://fluxcd.io/flux/components/source/ocirepositories/
[7]: https://github.com/fluxcd/source-controller/blob/v1.10.3/internal/oci/cosign/cosign.go
[8]: ../15-day-to-day-production-ops/03-image-signing-and-provenance.md
[9]: https://fluxcd.io/flux/components/kustomize/kustomizations/
[gitrepo-ctl]: https://github.com/fluxcd/source-controller/blob/v1.10.3/internal/controller/gitrepository_controller.go
[iua-ref]: https://fluxcd.io/flux/components/image/imageupdateautomations/
[iu-guide]: https://fluxcd.io/flux/guides/image-update/
[crd]: https://github.com/fluxcd/flux2/releases/download/v2.10.2/crd-schemas.tar.gz
[hr]: https://fluxcd.io/flux/components/helm/helmreleases/
[ks]: https://fluxcd.io/flux/components/kustomize/kustomizations/
[s1]: 04-gitops-argocd.md
[s2]: https://fluxcd.io/flux/faq/
[s3]: https://argo-cd.readthedocs.io/en/stable/operator-manual/architecture/
[s4]: https://fluxcd.io/flux/components/kustomize/kustomizations/#kubeconfig-remote-clusters
[s5]: 04-gitops-argocd.md
[s6]: ../11-advanced-production-patterns/06-multi-cluster-and-fleet.md
[s7]: https://fluxcd.io/flux/installation/configuration/multitenancy/
[s8]: 04-gitops-argocd.md
[s9]: https://fluxcd.io/flux/components/source/ocirepositories/
[s10]: https://argo-cd.readthedocs.io/en/stable/user-guide/oci/
[s11]: https://github.com/fluxcd/flux2/releases/download/v2.10.2/crd-schemas.tar.gz
[s12]: 04-gitops-argocd.md
[s13]: https://fluxcd.io/flux/guides/image-update/
[s14]: ../15-day-to-day-production-ops/04-multi-environment-promotion.md
[s15]: 05-progressive-delivery.md
[s16]: ../05-security/07-admission-control-and-policy-as-code.md
[s17]: https://fluxcd.io/flux/components/source/ocirepositories/
[s18]: https://github.com/fluxcd/flux2/releases/tag/v2.10.2
[s19]: https://fluxcd.io/flux/components/kustomize/kustomizations/
[s20]: https://fluxcd.io/flux/components/helm/helmreleases/
[s21]: https://fluxcd.io/flux/guides/image-update/
[s22]: https://github.com/fluxcd/source-controller/tree/v1.10.3
[s23]: https://fluxcd.io/flux/components/helm/helmreleases/
[s24]: https://fluxcd.io/flux/installation/configuration/multitenancy/
[s25]: https://argo-cd.readthedocs.io/en/stable/user-guide/helm/
[run2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50328114453
[prov]: https://fluxcd.io/flux/components/notification/providers/
[remote]: https://fluxcd.io/flux/components/kustomize/kustomizations/#kubeconfig-remote-clusters
[upg]: https://github.com/fluxcd/flux2/discussions/5572
