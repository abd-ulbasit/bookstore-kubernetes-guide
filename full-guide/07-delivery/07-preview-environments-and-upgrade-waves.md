# 07: Preview environments and fleet upgrade waves

> A pull request is reviewed on its diff, and nobody sees it run. A change
> applied to every cluster at once has no place to stop. This chapter uses one
> Argo CD ApplicationSet for both: it gives each open pull request a running
> copy, and it moves a fleet change through the clusters one wave at a time.

**Estimated time:** about 75 min read (an estimate from the length) · about 15
min hands-on with the script (the recorded run took about 10 minutes). Typing
every step by hand takes several hours.

**Tier:** A, kind on your machine. Run the lab only against clusters you own.

**Prerequisites:** [07.04](04-gitops-argocd.md): Argo CD, AppProjects and
sync waves · [07.05](05-progressive-delivery.md): the health gate inside one
cluster · [11.06][c1106]: the cluster generator and the hand-written cluster
Secret · [01.03](../01-core-workloads/03-resources-and-qos.md): LimitRange and
ResourceQuota

**You'll know after this:**

- say why one ApplicationSet fits both previews and fleet waves, and what its
  generator and its template each do
- run a preview for each open pull request, with its own namespace and quota,
  and see it removed when the pull request closes
- split a fleet into waves with RollingSync, and say what holds a wave back
- name the control that stops a pull request, a token or a bad release from
  reaching further than it should

<!-- tags: gitops, argocd, applicationset, preview-environments, rollingsync, progressive-delivery, multi-cluster, rbac, supply-chain -->

## Why this exists

A pull request is reviewed on its diff. The reviewer reads the YAML and the
code, and the change does not run anywhere until it is merged. That is a
useful check, but it is not a test of the running system. A fleet change has
the opposite problem. Once it is applied to every cluster at once, nothing
sits between the commit and the last cluster, so a bad change reaches all of
them before anyone sees it misbehave.

Both problems want the same thing: a place where a change runs first, is
checked, and only then goes further. This chapter builds that place with one
mechanism. An ApplicationSet takes a list and turns each item into an Argo CD
Application. For previews, the list is the open pull requests on the Git
server. For the fleet, the list is the clusters, and each cluster carries a
wave label.

The chapter does not repeat the earlier material it depends on.
[07.04](04-gitops-argocd.md) installs Argo CD and sets up the AppProjects and
sync waves. [07.05](05-progressive-delivery.md) covers the health gate that
holds a rollout inside one cluster. [11.06][c1106] explains the cluster
generator and the Secret that registers a cluster with Argo CD.
[01.03](../01-core-workloads/03-resources-and-qos.md) defines the LimitRange
and ResourceQuota that each preview namespace gets.

## Mental model

A preview is a function of an open pull request. The ApplicationSet's
generator lists the open pull requests on the Git server. The template makes
one Application for each item in that list, and each Application deploys into
its own namespace. When a pull request closes, the generator drops it from the
list, and the ApplicationSet removes its Application. The template sets the
cascading finalizer `resources-finalizer.argocd.argoproj.io` on each
Application, so Argo CD deletes what the Application created, the namespace
included. Nothing has to be cleaned up by hand.

The Git server is asked for its list on a timer. The generator docs list
webhooks for GitHub and GitLab only, so a Gitea generator polls on the
`requeueAfterSeconds` interval, which defaults to 30 minutes. A new pull
request can take up to one interval to appear as a preview. The template
parameters that name the preview, such as `number` and `head_sha`, come from
the same list.

A wave is a label. Each cluster's Application carries a wave name, and the
template copies that name into the Application's labels. The RollingSync
strategy selects Applications by those labels, in the steps it is given. It
syncs the first group, and it does not move to the next group until every
Application in the first group is Healthy. Health is the only signal the
strategy reads. It does not look at logs, metrics or the release notes.

RollingSync is a Beta feature in Argo CD, since v3.3.0. The
[progressive syncs page][progsync] says it is "generally considered stable,
but there may be unhandled edge cases". It has to be switched on in the
ApplicationSet controller, because it is not on by default. Three things
follow from how it works:

- RollingSync turns autosync off for every Application it generates, so every
  sync goes through the strategy. The controller logs a warning for each
  Application whose spec still asks for autosync.
- An Application that no step matches is not synced by the strategy. Someone
  has to sync it by hand.
- Sync windows and the Application's retry settings still apply inside a wave.

The strategy does not undo a bad wave. The docs describe no rollback. A
rollback is a commit that puts the old release back into Git, and Argo CD then
syncs that commit to the wave. The lab run below shows the canary held in
its bad state until that commit arrives:

<!-- gate: output -->
```text
NAME      WAVE     SYNC        HEALTH
web-b     rest     OutOfSync   Healthy
web-hub   canary   Synced      Degraded
```

The two columns that matter are SYNC and HEALTH. SYNC says whether the live
objects match Git. HEALTH is the health Argo CD computes for the Application.
The canary is Degraded, so the `rest` wave is held. The cluster in that wave
still runs the release that was live before, and its Application shows
OutOfSync because the strategy has not ordered its sync. The bad release is
running on the canary cluster only, and it stays there until a commit replaces
it.

Argo CD marks a Deployment Degraded once its Progressing condition has the
reason `ProgressDeadlineExceeded`. The [Argo CD health source][healthsrc]
has that rule, and the [Kubernetes Deployment page][k8sdeploy] defines the
condition. A wave is held on that Degraded state, not on a timer.

The two mechanisms share one shape. A list goes in, one Application comes out
per item, and a finalizer or a strategy decides what happens when the list
changes or an item fails. Keep that shape in mind when you read the threat
table, because each control below sits on one of the three parts: the list,
the template, or the strategy.

## Threats and controls

Each row is a way a preview or a wave could reach further than it should, and
the control this chapter sets against it. The lab steps in brackets are the
ones that show the control, as output or as configuration.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A pull request author raises their own quota, or names another namespace (partly controlled) | The quota, LimitRange and NetworkPolicy are read from `main`, and the AppProject `previews` allows namespaced objects only in namespaces named `p07-07-pr-*`. The project does not stop a pull request from adding its own quota, LimitRange, NetworkPolicy or Namespace under `deploy/`, and the lab did not try that, so the fence is open on that path. The fix is two sources under two projects (see step 8). (lab steps 5, 6, 7, 8) | [01.03](../01-core-workloads/03-resources-and-qos.md) for quota; [07.04](04-gitops-argocd.md) for AppProjects |
| The generator calls a Git server an attacker named | `applicationsetcontroller.allowed.scm.providers` in `argocd-cmd-params-cm` names the one Git API the generator may call. Any other `api` URL puts an error condition on the ApplicationSet and creates no Application. An unset or empty list allows every `api` URL, so the control exists only once you set it. `applicationsetcontroller.enable.tokenref.strict.mode: "true"` limits `tokenRef` to Secrets labelled `argocd.argoproj.io/secret-type: scm-creds`, so an ApplicationSet author cannot send another Secret's token to a server they chose. (lab steps 6, 12) | [Argo CD, allowed SCM providers][scmallow] |
| The reaper holds a key that can change more than it should | Each job gets its own token with only the scopes it needs. Argo CD reads with `read:repository`. The reaper writes with `write:repository` and `write:issue`, and nothing else. (lab steps 4, 11) | [07.04](04-gitops-argocd.md) for read-only repository credentials |
| An Argo CD token for cluster b reaches beyond one namespace | The token is bound by a Role, and a Role is namespaced, so it grants nothing outside the namespace it lives in ([Kubernetes RBAC][rbac]). The cluster Secret sets `namespaces` to that namespace and `clusterResources` to `"false"`, and `resource.inclusions` limits the kinds Argo CD tracks. The lab did not try the token outside `p07-07-app`, so this rests on the RBAC page and not on a refusal in the transcript. (lab step 17) | [11.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md) for the cluster Secret |
| A bad change reaches every cluster at once | The first wave is the canary (the hub in the lab only; see the production notes). Wave 2 starts only when the canary is Healthy, and a Degraded canary holds it. A held canary leaves cluster b on the last good release. (lab steps 21, 22) Step 24 shows the other failure, where wave 2 starts and stalls Degraded. | [07.05](05-progressive-delivery.md) for the health gate; [15.04](../15-day-to-day-production-ops/04-multi-environment-promotion.md) for promotion |
| Preview data or secrets come from production | The lab's previews hold no data and no secrets: each one is built from the pull request and the platform path only. Seeding data and issuing secrets are not run here, so the chapter makes no claim about them. | [07.04](04-gitops-argocd.md) for the repository credentials Argo CD holds |
| A preview runs forever | A reaper CronJob closes pull requests that have not been updated for a TTL. Closing a pull request removes its Application and namespace. (lab steps 10, 11) | This chapter, the reaper section below |

Steps 8, 12, 18, 22 and 24 are deliberate failures with captured output: the
quota refuses a Pod, the allow-list refuses a server, a strategy the
controller does not read orders nothing, the canary holds wave 2, and a quota
that lives only in cluster b stops wave 2. The other rows show
configuration and its recorded effect. The lab did not try a pull request that
edits the quota, names another namespace, or adds a NetworkPolicy, a quota or
a Namespace under `deploy/`, so those claims rest on how the sources and the
project are written, and not on a refusal in the transcript. It also did not
run the allow-list empty, or a `tokenRef` that strict mode refuses. Those two
rest on Argo CD's source, which step 6 cites. It did not use the cluster b
token against another namespace either: that limit comes from a Role being
namespaced, as the [RBAC page][rbac] describes.

What the docs do not promise matters as much. The progressive syncs page
says a wave must become Healthy before the next one starts, but it does not say
what happens to a wave that stays Degraded for a long time. The lab held the
`rest` wave for the window it watched and nothing more. Plan for a held wave to
need a person, and do not treat the hold as a timeout.

The reaper is the last control in the table. It runs as a CronJob in the
Gitea namespace. Each run closes the open pull requests that have not been
updated since the TTL cutoff, and the generator then removes their previews.
A pull request updated after the cutoff is not closed, so its preview stays.


## Diagrams

### The preview loop (Mermaid)

A pull request is the only input. The ApplicationSet controller polls
Gitea for open pull requests, and each one becomes an Application. Closing
the pull request removes the Application, and Argo CD prunes what it made.

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant Gitea
    participant Ctrl as ApplicationSet controller
    participant Argo as Argo CD
    participant Cluster
    Dev->>Gitea: open pull request
    loop every requeueAfterSeconds (20 in the lab, 30 min by default)
        Ctrl->>Gitea: list open pull requests
    end
    Ctrl->>Argo: create Application preview-N
    Argo->>Cluster: platform path from main, PR path from head_sha
    Note over Cluster: both land in namespace p07-07-pr-N
    Dev->>Gitea: close pull request
    Ctrl->>Argo: pull request gone, drop Application preview-N
    Argo->>Cluster: prune p07-07-pr-N
```

### Two waves across two clusters (ASCII)

Part B rolls a change in two waves. Wave 2 starts only after wave 1 is
Healthy. Both clusters sit on the same Docker network.

```text
  hub cluster                                cluster b
  +--------------------------+               +--------------------------+
  | Argo CD, the Git server  |               |                          |
  | wave 1: canary (hub)     |  --------->   | wave 2: the rest         |
  +--------------------------+  only after   +--------------------------+
                                wave 1 is
                                Healthy

  Both clusters share one Docker network, so Argo CD reaches cluster b
  by its name on that network.
```

## Hands-on: previews and waves

**Run it with its script.** The first block below starts it. The others show
what [labs/07-07.sh](../examples/security-lab/labs/07-07.sh) runs, so do not
paste them as they stand.

Part A builds preview environments on one kind cluster. Part B builds two
clusters and rolls a change across them in waves. The two parts are one
script, [labs/07-07.sh](../examples/security-lab/labs/07-07.sh). Run it from
the root of the repository. `PARTS=A` or `PARTS=B` runs one part, and the
default runs both.

```bash
bash full-guide/examples/security-lab/labs/07-07.sh
PARTS=A bash full-guide/examples/security-lab/labs/07-07.sh
PARTS=B bash full-guide/examples/security-lab/labs/07-07.sh
```

The script needs a Docker engine on the same machine, and `git`, `curl`,
`jq`, `openssl` and `base64`. It downloads kind, kubectl and Helm itself, at
pinned releases, so you do not install them. It keeps its work directory under
`~/.cache`, and `LAB_TMPDIR` moves it. Colima and Docker Desktop share only
your home directory with their VM, and a kind mount from `/tmp` or
`/var/folders` arrives empty there. The recording was made on Linux, and the
lab was not run on macOS. The script supports Linux on amd64 or arm64 and
macOS on Apple silicon, and it exits on any other platform, so Intel Macs are
not supported.

The script prints every command and its output, so you can compare your run
with the recorded
[transcript](../examples/security-lab/evidence/07-07.txt) line by line.
Steps carry the transcript's numbers. A step marked deliberate shows a
control refusing work, and the refusal is the point of the step.

Four blocks in this chapter show a fragment where the script holds the whole
file: the kind cluster config (step 2) and the ApplicationSets of steps 7, 12
and 17. The gates read `{{` in a chapter block as Helm template text, and the
`image` of a kind node as a Pod's. A Go-template ApplicationSet carries `{{`
by design, and a kind config carries the node image, so each of those blocks
starts below the `kind:` line and says what it leaves out. The lab script
writes the complete files, and the chapter's other manifests are complete.

### Lab header

These values come from the recorded run. A different version can change what
the transcript shows.

- Tier A, kind. Run it only against clusters you own.
- Kubernetes v1.37.0 node image, kubectl v1.37.2, Helm v3.22.1, kind v0.33.0.
- Argo CD v3.5.6 (chart 10.11.6, as in
  [the GitOps chapter](04-gitops-argocd.md)). Argo CD v3.6.7 was the latest
  release on 2026-12-18, and the lab does not run it.
- Gitea 1.27.0 (chart 12.7.0, rootless image digest
  sha256:414ba5b2...), agnhost 2.56.
- Recorded on a GitHub-hosted runner with 4 vCPU, about 16 GiB of memory and
  amd64, in [run 50454031362][run], attempt 1. The lab step took about 10
  minutes.

The transcript header says the kind cluster has 0 nodes. The script deletes
its clusters before the harness writes the header, so the header describes
the host after the run, not during it.

Measured footprint, from the same run (steps 9, 13 and 25):

- Part A: one node container at 1.292 GiB. Each preview Pod's working set was
  5 or 6 MiB.
- Part B: the hub at 1.18 GiB and cluster b at 611.3 MiB, about 1.8 GiB
  together.
- Memory pressure (`some avg10`) read 0.00 both times.

Run the script alone, with no other heavy work on the machine. It builds its
clusters with a kubeconfig of its own, so no cluster of yours is touched. It
refuses to run if a cluster of the same name already exists, checks that the
kubectl context starts with `kind-`, and refuses a Docker endpoint on a remote
host. It deletes its clusters when it exits. Part A deletes its cluster before
Part B builds two, so the two parts never share the machine.

The recording is the final run of the lab. These things did not work in
earlier runs, and each one is fixed in the script:

- The reaper's schedule fired during the lab. Pull requests 2 and 3 were
  already closed when the manual run started, and the schedule is the only
  other thing in the lab that closes a pull request, so a scheduled run got
  there first. The manual run closed none, and its log said so. The CronJob
  is now suspended.
- The runner had no Git identity, so `git commit` failed and no pull
  request was opened. The script now passes `user.name` and `user.email` on
  each Git call.
- The branch name `feature/footer` is not a valid label value, so the API
  server refused the Deployment and the Application reported a SyncError. The
  release label now holds the branch name with `/` replaced by `-`.
- Cluster b showed Unknown with `configmaps is forbidden`. Argo CD lists
  every kind it can discover in a namespaced cluster, so the Role and the
  `resource.inclusions` setting have to name the same kinds (step 17).
- The first bad release probed a path that agnhost answers with 200, so the
  canary never degraded. Release v3 now probes a port nothing listens on.
- The leak check flagged an email address in the first transcript.
- A variable substitution printed `12.7.0_SHA` where the chart checksum
  belonged.

### Part A, steps 1 to 6: the cluster, Gitea, Argo CD and the fence

Part A runs on one kind cluster. Gitea hosts the repository, and Argo CD
reads it. Every preview is fenced into its own namespace, with a quota and a
default-deny network policy, before any pull request is opened.

**Step 1: the tools.** The script checks each tool against a published
SHA-256 before it runs it. The three checks print like this.

<!-- gate: output -->
```text
kind v0.33.0: sha256 aee6151561422756... matches the pin and the published file
kubectl v1.37.2: sha256 c04487523e7aa7d1... matches the pin and the published file
helm v3.22.1: sha256 896cf63684a42a72... matches the pin and the published file
```

You can check the versions yourself.

```bash
kind version; kubectl version --client | head -1; helm version --short
```

<!-- gate: output -->
```text
kind v0.33.0 go1.26.7 linux/amd64
Client Version: v1.37.2
v3.22.1+gd6c1a0e
```

**Step 2: a kind cluster of its own.** The cluster has one control-plane node,
the node image of the [00.07](../00-foundations/07-local-cluster-setup.md)
cluster, and the same Pod Security admission file, so `restricted` is the
default for every namespace nobody labelled. The etcd flag `unsafe-no-fsync`
skips the fsync on each write. That makes a lab cluster faster, and it can
lose data if the node crashes. Treat every lab cluster as disposable, and do
not reuse this config for one you care about. The script writes the file
below as `kind-p07-07-a.yaml`, under its first three lines, `kind: Cluster`,
`apiVersion: kind.x-k8s.io/v1alpha4` and `name: p07-07-a`. Part B uses the
same file with two other names.

```yaml
# kind-p07-07-a.yaml, from `nodes:` down
nodes:
  - role: control-plane
    image: kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
    extraMounts:
      - hostPath: <tmp>/policies/pod-security-admission.yaml
        containerPath: /etc/kubernetes/policies/pod-security-admission.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              - {name: unsafe-no-fsync, value: "true"}   # lab clusters are disposable
        apiServer:
          extraArgs:
            - {name: admission-control-config-file, value: /etc/kubernetes/policies/pod-security-admission.yaml}
          extraVolumes:
            - {name: pod-security-config, hostPath: /etc/kubernetes/policies, mountPath: /etc/kubernetes/policies, readOnly: true, pathType: DirectoryOrCreate}
```

`<tmp>` is the script's temporary directory, where it copies
`examples/security-lab/kind/pod-security-admission.yaml`. The script creates
the cluster with the command below, adds `--kubeconfig` for a file of its own,
and keeps two lines of kind's output.

```bash
kind create cluster --config kind-p07-07-a.yaml
```

<!-- gate: output -->
```text
Creating cluster "p07-07-a" ...
Set kubectl context to "kind-p07-07-a"
kubectl context: kind-p07-07-a
```

**Step 3: Gitea 1.27.0 in a restricted namespace.** Gitea runs under the
`restricted` Pod Security level, with the baseline from
[chapter 01.01](../01-core-workloads/01-pods.md#baseline). It uses SQLite for
its database, memory for sessions and cache, and the level queue, so there is
no Valkey and no PostgreSQL subchart. Persistence is off, so a deleted Pod
loses its repositories, which a lab accepts and a real server would not. The
script saves this as `namespaces-a.yaml`. Argo CD's namespace is made here
too.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-gitea
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

The admin password is made at run time and lives only in a Secret. Generate it
in your shell, then apply the namespaces and create the Secret:

```bash
ADMIN_PW=$(openssl rand -hex 16)
kubectl apply -f namespaces-a.yaml
kubectl create secret generic gitea-admin -n p07-07-gitea --from-literal=username=preview-admin --from-literal=password="$ADMIN_PW"
```

<!-- gate: output -->
```text
namespace/p07-07-argocd created
namespace/p07-07-gitea created
```

<!-- gate: output -->
```text
secret/gitea-admin created
```

The chart is downloaded from [dl.gitea.com][giteachart], and the script
stops if its SHA-256 does not match the pin. The pin is the digest in the
repository's own index. The `sha256_of` function is `sha256sum` or
`shasum -a 256`, whichever the host has.

```bash
GITEA_CHART_SHA=5881ef9c59400bee2d5547e77c4cd0efb925143c2f5d93fb4f38446db76b0167
curl -fsSL -o charts/gitea.tgz https://dl.gitea.com/charts/gitea-12.7.0.tgz && echo "chart sha256 $(sha256_of charts/gitea.tgz), pinned $GITEA_CHART_SHA"
[ "$(sha256_of charts/gitea.tgz)" = "$GITEA_CHART_SHA" ] || { echo "MISMATCH, do not install"; exit 1; }
```

<!-- gate: output -->
```text
chart sha256 5881ef9c59400bee2d5547e77c4cd0efb925143c2f5d93fb4f38446db76b0167, pinned 5881ef9c59400bee2d5547e77c4cd0efb925143c2f5d93fb4f38446db76b0167
```

The values file is `gitea-values.yaml`. The image is pinned by digest, and
the chart runs it rootless as user 1000. The chart's `podSecurityContext` and
`containerSecurityContext` are empty by default, so this file sets them to the
baseline. The subcharts and the test Pod are switched off.

The file also sets `serviceAccount`. In chart 12.7.0, `serviceAccount.create`
defaults to `false`, and the Deployment then sets no `serviceAccountName`, so
the Pod would run as the namespace's `default` ServiceAccount with a token
mounted. The
[baseline](../01-core-workloads/01-pods.md#baseline-service-account) gives
each workload a ServiceAccount of its own and mounts no token, and Gitea never
calls the Kubernetes API. So the file creates a ServiceAccount named `gitea`
and sets `automountServiceAccountToken: false` on it. The chart takes both
keys.

```yaml
image:
  tag: "1.27.0"
  digest: sha256:414ba5b2b1163480e9ed4213a989cd798579cfa88582a2359303273009b2b852
  rootless: true
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  fsGroup: 1000
  seccompProfile:
    type: RuntimeDefault
containerSecurityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
serviceAccount:
  create: true
  automountServiceAccountToken: false
persistence:
  enabled: false
valkey-cluster:
  enabled: false
postgresql-ha:
  enabled: false
postgresql:
  enabled: false
test:
  enabled: false
resources:
  requests:
    cpu: 100m
    memory: 192Mi
  limits:
    memory: 512Mi
initContainers:
  resources:
    requests:
      cpu: 50m
      memory: 64Mi
    limits:
      memory: 256Mi
gitea:
  admin:
    existingSecret: gitea-admin
    passwordMode: keepUpdated
    email: "preview@example.invalid"
  config:
    database:
      DB_TYPE: sqlite3
    session:
      PROVIDER: memory
    cache:
      ADAPTER: memory
    queue:
      TYPE: level
    indexer:
      ISSUE_INDEXER_TYPE: db
      REPO_INDEXER_ENABLED: false
    service:
      DISABLE_REGISTRATION: true
    security:
      INSTALL_LOCK: true
```

The install waits until the Pod is Ready. The script prints the first lines of
Helm's report, the Pod, and the image it runs.

```bash
helm install gitea charts/gitea.tgz -n p07-07-gitea -f gitea-values.yaml --wait --timeout 8m | head -3
```

<!-- gate: output -->
```text
NAME: gitea
LAST DEPLOYED: Sat Dec 19 06:24:23 2026
NAMESPACE: p07-07-gitea
```

```bash
kubectl -n p07-07-gitea get pods
```

<!-- gate: output -->
```text
NAME                     READY   STATUS    RESTARTS   AGE
gitea-68494545d9-w4hd2   1/1     Running   0          28s
```

```bash
kubectl -n p07-07-gitea get pods -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{end}'
```

<!-- gate: output -->
```text
docker.gitea.com/gitea:1.27.0-rootless@sha256:414ba5b2b1163480e9ed4213a989cd798579cfa88582a2359303273009b2b852
```

The Pod's ServiceAccount and volumes show that no token is mounted. A mounted
token appears as a projected volume named `kube-api-access-` and a suffix, and
the list has none:

```bash
kubectl -n p07-07-gitea get pods -o jsonpath='serviceAccountName={.items[0].spec.serviceAccountName}{"\n"}{range .items[0].spec.volumes[*]}volume={.name}{"\n"}{end}'
```

<!-- gate: output -->
```text
serviceAccountName=gitea
volume=init
volume=config
volume=inline-config-sources
volume=temp
volume=data

check: PASS Gitea is Ready and runs the pinned image

check: PASS Gitea runs as its own ServiceAccount with no token volume
```

**Step 4: the repository and two tokens.** The repository is private and is
called `shop`. Argo CD gets a token that can only read. The reaper, the
clean-up job of step 11, gets a token that can write issues and repositories.
A few lines of shell set up the rest of the lab. A port-forward reaches Gitea
from the host, `gt` calls the Gitea API as the admin, and `gitp` runs Git with
the admin's credentials in a header and with an identity, because a runner has
none.

`UP` holds `users`, the first segment of Gitea's token path. The script keeps
it in a variable so that the file holds no string that this repository's
host-path check reads as a home directory.

```bash
kubectl -n p07-07-gitea port-forward svc/gitea-http 3007:3000 >/dev/null 2>&1 &
until curl -fsS http://127.0.0.1:3007/api/healthz >/dev/null 2>&1; do sleep 2; done
AUTH="Authorization: Basic $(printf 'preview-admin:%s' "$ADMIN_PW" | base64 | tr -d '\n')"
UP=users
gt() { curl -fsS -X "$1" -H "$AUTH" -H 'Content-Type: application/json' ${3:+-d "$3"} "http://127.0.0.1:3007/api/v1$2"; }
gitp() { git -c credential.helper= -c "http.extraHeader=$AUTH" -c user.name=lab -c user.email=lab@example.invalid "$@"; }
ARGO_TOKEN=$(gt POST "/$UP/preview-admin/tokens" '{"name":"argocd-read","scopes":["read:repository"]}' | jq -r .sha1)
REAPER_TOKEN=$(gt POST "/$UP/preview-admin/tokens" '{"name":"reaper","scopes":["write:repository","write:issue"]}' | jq -r .sha1)
```

Now create the repository and list the tokens' scopes.

```bash
gt POST /user/repos '{"name":"shop","default_branch":"main","private":true}' | jq -r '.full_name + " private=" + (.private|tostring)'
```

<!-- gate: output -->
```text
preview-admin/shop private=true
```

```bash
gt GET "/$UP/preview-admin/tokens" | jq -r '.[] | .name + ": " + (.scopes | join(","))'
```

<!-- gate: output -->
```text
argocd-read: read:repository
reaper: write:issue,write:repository
```

The scopes are the smallest the two jobs need. Argo CD reads the repository
and lists pull requests, and it cannot write. The reaper closes stale pull
requests, so it can write, and it holds no more than that.

**Step 5: the platform path and the pull request path.** The repository has
two paths. The platform path, `platform/preview-base`, is read from `main`. The
pull request path, `deploy`, is read from the head commit of each pull
request. The namespace, the quota and the network policy belong to the
platform, and the ApplicationSet reads them from `main`, so a pull request
has no need to supply them. Nothing stops it from adding such objects under
`deploy/`, though, because the project of step 6 cannot tell the two paths
apart (step 8 comes back to this). The platform files:

```yaml
# platform/preview-base/kustomization.yaml
resources: [namespace.yaml, quota.yaml, limitrange.yaml, networkpolicy.yaml]
```

```yaml
# platform/preview-base/namespace.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: preview
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
    preview.guide/managed: "true"
```

```yaml
# platform/preview-base/quota.yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: preview
spec:
  hard:
    pods: "4"
    requests.cpu: 200m
    requests.memory: 256Mi
    limits.memory: 512Mi
```

```yaml
# platform/preview-base/limitrange.yaml
apiVersion: v1
kind: LimitRange
metadata:
  name: preview
spec:
  limits:
    - type: Container
      defaultRequest:
        cpu: 10m
        memory: 16Mi
      default:
        memory: 64Mi
      max:
        memory: 128Mi
```

```yaml
# platform/preview-base/networkpolicy.yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
```

The namespace's name, `preview`, is a placeholder. The ApplicationSet's
Kustomize `namespace` field renames the Namespace object and puts every other
object in it. The label `preview.guide/managed` lets later steps list the
preview namespaces and nothing else.

A quota on CPU or memory means every new Pod must set a request or a limit
for it, or the API server rejects it. A LimitRange supplies those values when
a Pod leaves them out. The [ResourceQuota][quota] and [LimitRange][limitrange]
pages describe both rules.

The pull request path is one Deployment and its ServiceAccount, with the
baseline from [chapter 01.01](../01-core-workloads/01-pods.md#baseline) in
full. Its progress deadline is 30 seconds, so a stuck rollout turns Degraded
quickly. The readiness probe asks agnhost for `/hostname`. The lab runs agnhost
as UID and GID 65534, and the image is pinned by digest, with the tag in a
comment.

```yaml
# deploy/kustomization.yaml
resources: [app.yaml]
```

```yaml
# deploy/app.yaml, as committed to main
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  progressDeadlineSeconds: 30
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
        release: main
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
          args: ["netexec", "--http-port=8080", "--udp-port=8081"]
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /hostname
              port: 8080
            periodSeconds: 3
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 64Mi
            limits:
              memory: 64Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 16Mi
```

The script keeps these files in a clone called `shop` and commits them to
`main`. A function `web_yaml` in the script prints the Deployment above with
the replica count, the `release` label, the probe port and the memory request
as arguments. Pull requests use it through the helper `open_pr`, which makes a
branch off `main`, changes `deploy/app.yaml`, pushes the branch and opens the
pull request. The branch name goes into the `release` label with `/` replaced
by `-`, because a label value cannot hold a slash.

```bash
open_pr() {
  git checkout -q main && git checkout -q -b "$1"
  web_yaml "$2" "${1//\//-}" 8080 64Mi > deploy/app.yaml
  gitp commit -qam "$3" && gitp push -q http://127.0.0.1:3007/preview-admin/shop.git "$1" 2>/dev/null
  gt POST /repos/preview-admin/shop/pulls "{\"head\":\"$1\",\"base\":\"main\",\"title\":\"$3\"}" | jq -r '"pull request #" + (.number|tostring) + " " + .state + ", head " + .head.ref'
}
```

Commit `main` and push it to Gitea before any pull request exists. The listing
confirms the branch is there.

```bash
git init -q -b main
git add -A && gitp commit -q -m 'the platform path and the shop deployment'
gitp push -q http://127.0.0.1:3007/preview-admin/shop.git main 2>/dev/null
```

```bash
gitp ls-remote http://127.0.0.1:3007/preview-admin/shop.git | cut -c42-
```

<!-- gate: output -->
```text
HEAD
refs/heads/main
```

**Step 6: Argo CD 3.5.6 and the fence.** Argo CD installs from the chart
`argo-cd` 10.11.6, which the script pulls from its OCI registry and installs
only if Helm reports the pinned digest. The values follow
[07.04](04-gitops-argocd.md): the local admin is off, there is no Dex and no
API server, and the chart's default-deny ingress is on. Only the repo server,
the application controller and the ApplicationSet controller run. Save the
values as `argo-values.yaml`.

```yaml
global:
  image:
    tag: v3.5.6@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335
  networkPolicy:
    create: true
    defaultDenyIngress: true
configs:
  cm:
    admin.enabled: false
    timeout.reconciliation: 60s
dex:
  enabled: false
notifications:
  enabled: false
server:
  replicas: 0
applicationSet:
  replicas: 1
  resources:
    requests:
      cpu: 50m
      memory: 64Mi
    limits:
      memory: 256Mi
controller:
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      memory: 768Mi
repoServer:
  automountServiceAccountToken: false
  resources:
    requests:
      cpu: 50m
      memory: 128Mi
    limits:
      memory: 512Mi
  copyutil:
    resources:
      requests:
        cpu: 10m
        memory: 32Mi
      limits:
        memory: 64Mi
redis:
  automountServiceAccountToken: false
  image:
    repository: docker.io/library/redis
    tag: 8.6.4-alpine@sha256:2cc044fc5a07c9b701f8f1255a309ae9ad7856e694ac03513bf3648c01e40763
  resources:
    requests:
      cpu: 20m
      memory: 32Mi
    limits:
      memory: 128Mi
redisSecretInit:
  resources:
    requests:
      cpu: 10m
      memory: 32Mi
    limits:
      memory: 128Mi
```

The allow-list is not in the file. It goes in on the install command, and it
names the one Gitea service the ApplicationSet controller may call. The
[Argo CD page][scmallow] describes the setting.

An empty or unset allow-list allows every `api` URL. In Argo CD v3.5.6,
`ScmProviderAllowed` returns no error when the list is empty or the generator
names no `api` ([source][scmsrc]), and the controller's flag help says
"Default: Empty = all". The lab always sets the list, and it did not run a
case without one, so that claim rests on the source. Without the list, anyone
who can create an ApplicationSet can name a server of their own in `api`.

The install command sets a second value for the same reason. A pull request
generator names a Secret in its `tokenRef`, and the Secret is read from the
Argo CD namespace. An ApplicationSet author could name any Secret there and
send its token to the server in `api`. The Argo CD page calls it highly
recommended to switch on `applicationsetcontroller.enable.tokenref.strict.mode`.
With it on, the controller reads only a Secret that carries the label
`argocd.argoproj.io/secret-type: scm-creds` ([source][tokenrefsrc]), and the
`gitea-pr-token` Secret below has it. The lab turned strict mode on and did not
try a `tokenRef` that it refuses.

```bash
ARGO_CHART_DIGEST=sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6 -d charts 2>&1 | tee pull.out | tail -2
grep -q "Digest: $ARGO_CHART_DIGEST" pull.out || { echo "MISMATCH, do not install"; exit 1; }
helm install argocd charts/argo-cd-10.11.6.tgz -n p07-07-argocd -f argo-values.yaml --set-string 'configs.params.applicationsetcontroller\.allowed\.scm\.providers=http://gitea-http.p07-07-gitea.svc.cluster.local:3000/' --set-string 'configs.params.applicationsetcontroller\.enable\.tokenref\.strict\.mode=true' --wait --timeout 8m | head -3
```

The pull prints its digest, which the script compares with the pin, and the
install prints the head of its report.

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
NAME: argocd
LAST DEPLOYED: Sat Dec 19 06:25:01 2026
NAMESPACE: p07-07-argocd
```

```bash
kubectl -n p07-07-argocd get pods
```

<!-- gate: output -->
```text
NAME                                               READY   STATUS      RESTARTS   AGE
argocd-application-controller-0                    1/1     Running     0          15s
argocd-applicationset-controller-55c5c9fb4-9487k   1/1     Running     0          15s
argocd-redis-564c45459f-w2nrw                      1/1     Running     0          15s
argocd-redis-secret-init-9gvbr                     0/1     Completed   0          23s
argocd-repo-server-dbcbc8696-zmffn                 1/1     Running     0          15s
```

The allow-list must name only the Gitea service, and strict mode must be on:

```bash
echo "allowed SCM providers: $(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.allowed\.scm\.providers}')"
echo "tokenRef strict mode: $(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.tokenref\.strict\.mode}')"
```

<!-- gate: output -->
```text
allowed SCM providers: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/
```

<!-- gate: output -->
```text
tokenRef strict mode: true
```

The fence has two more parts. The first is three NetworkPolicies on the Gitea
namespace, saved as `netpol-a.yaml`. The default-deny policy blocks all
traffic. The second lets in Gitea's port 3000 from the Argo CD repo server and
ApplicationSet controller, and from the reaper's Pods. The third lets every
Pod in the namespace out to DNS and to Gitea on port 3000, which is how the
reaper reaches the API.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p07-07-gitea
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gitea-ingress
  namespace: p07-07-gitea
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: gitea
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p07-07-argocd
          podSelector:
            matchExpressions:
              - key: app.kubernetes.io/name
                operator: In
                values: [argocd-repo-server, argocd-applicationset-controller]
        - podSelector:
            matchLabels:
              app: reaper
      ports:
        - protocol: TCP
          port: 3000
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: dns-and-gitea
  namespace: p07-07-gitea
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
    - to:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: gitea
      ports:
        - protocol: TCP
          port: 3000
```

The second part is Argo CD's own objects, saved as `argo-a.yaml`. The
repository Secret holds the read-only token from step 4. The pull request
generator reads the same token from its own Secret, labelled for strict mode.
The AppProject `previews` is the fence around what a preview may do. It
accepts one repository, only namespaces named `p07-07-pr-*` on this cluster,
one cluster-scoped kind (a Namespace) and five namespaced kinds.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: shop-repo
  namespace: p07-07-argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/preview-admin/shop.git
  username: preview-admin
  password: <the argocd-read token from step 4>
---
apiVersion: v1
kind: Secret
metadata:
  name: gitea-pr-token
  namespace: p07-07-argocd
  labels:
    argocd.argoproj.io/secret-type: scm-creds
stringData:
  token: <the argocd-read token from step 4>
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: previews
  namespace: p07-07-argocd
spec:
  description: Pull request previews, one namespace each, named p07-07-pr-NUMBER.
  sourceRepos:
    - http://gitea-http.p07-07-gitea.svc.cluster.local:3000/preview-admin/shop.git
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p07-07-pr-*
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
  namespaceResourceWhitelist:
    - group: ""
      kind: ServiceAccount
    - group: ""
      kind: ResourceQuota
    - group: ""
      kind: LimitRange
    - group: apps
      kind: Deployment
    - group: networking.k8s.io
      kind: NetworkPolicy
```

The script applies both files together and prints one line for each object.
The token is a read token, and the lab's repository holds no secret of value,
so the lab keeps it as a plain Secret. [07.04](04-gitops-argocd.md) covers
repository credentials, and [15.05][c1505] covers how secrets reach a cluster
in production.

```bash
kubectl apply -f netpol-a.yaml -f argo-a.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/gitea-ingress created
networkpolicy.networking.k8s.io/dns-and-gitea created
secret/shop-repo created
secret/gitea-pr-token created
appproject.argoproj.io/previews created
```

The last check confirms that both controllers are running.

<!-- gate: output -->
```text
check: PASS the application controller and the ApplicationSet controller are Ready
```


### Part A, step 7: the ApplicationSet and three pull requests

Step 7 turns open pull requests into previews. You apply one ApplicationSet.
Its pull request generator asks Gitea for the open pull requests and makes one
Application for each. Then you open three pull requests. The first asks for one
replica, the second for two, and the third, which step 8 is about, for six.
The script saves the ApplicationSet as `appset-a.yaml`, an
`argoproj.io/v1alpha1` ApplicationSet named `previews` in `p07-07-argocd`.
Here is its `spec`.

```yaml
# appset-a.yaml, the spec
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - pullRequest:
        gitea:
          owner: preview-admin
          repo: shop
          api: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/
          tokenRef:
            secretName: gitea-pr-token
            key: token
        requeueAfterSeconds: 20
  template:
    metadata:
      name: 'preview-{{.number}}'
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: previews
      sources:
        - repoURL: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/preview-admin/shop.git
          targetRevision: main
          path: platform/preview-base
          kustomize:
            namespace: 'p07-07-pr-{{.number}}'
        - repoURL: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/preview-admin/shop.git
          targetRevision: '{{.head_sha}}'
          path: deploy
          kustomize:
            namespace: 'p07-07-pr-{{.number}}'
            commonAnnotations:
              preview.guide/branch: '{{.branch}}'
              preview.guide/head-sha: '{{.head_short_sha}}'
      destination:
        server: https://kubernetes.default.svc
        namespace: 'p07-07-pr-{{.number}}'
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        retry:
          limit: 3
          backoff:
            duration: 10s
            factor: 2
            maxDuration: 1m
```

Four parts of it matter for security and for clean-up.

- **The generator.** `pullRequest.gitea` names the owner, `preview-admin`,
  and the repository, `shop`. It sets the Gitea API URL and reads its token
  from a Secret through `tokenRef`. With the SCM provider allow-list set, the
  `api` URL must match an entry in it, or the ApplicationSet controller
  rejects the generator ([the allow-list][scmallow]). The lab sets
  `requeueAfterSeconds` to 20, and the generator's default is 30 minutes
  ([pull request generator][prgen]).
- **The name.** The template names each Application `preview-{{.number}}`,
  so pull request 1 becomes `preview-1`.
- **The finalizer.** The template sets `resources-finalizer.argocd.argoproj.io`
  on each Application. Without it, deleting the Application leaves its
  resources, the namespace included, in the cluster. [Application
  deletion][appdel] explains this.
- **The two sources.** The first source is the platform path at `main`. Its
  Kustomize `namespace` is `p07-07-pr-{{.number}}`. The second source is the
  pull request's head commit, `{{.head_sha}}`, with the same namespace. Its
  `commonAnnotations` record `{{.branch}}` and `{{.head_short_sha}}`, so each
  object from the pull request path carries the branch and the commit it came
  from.

Kustomize's `namespace` field also renames the Namespace object itself, so the
namespace is created under the name the generator gives it. The lab checked
that with `kubectl kustomize` before it relied on it, and the namespaces in the
output below confirm it. The automated sync policy turns on `prune`, which
removes an object that a pull request no longer contains, and `selfHeal`,
which puts back an object someone changed by hand. It also sets a retry.

The generator's page says only admins should create ApplicationSets
([pull request generator][prgen]). The ApplicationSet is the control point for
every preview, so review its file as you review the platform path.

The script applies it from the `shop` clone, one directory below the file,
and then opens the three pull requests with `open_pr` from step 5. The
arguments are the branch, the replica count and the title.

```bash
kubectl apply -f ../appset-a.yaml
```

<!-- gate: output -->
```text
applicationset.argoproj.io/previews created
```

```bash
open_pr feature/header 1 'pr 1: a new header'
```

<!-- gate: output -->
```text
pull request #1 open, head feature/header
```

```bash
open_pr feature/footer 2 'pr 2: a new footer'
```

<!-- gate: output -->
```text
pull request #2 open, head feature/footer
```

```bash
open_pr feature/oversized 6 'pr 3 (deliberate): six replicas against a quota of 256Mi'
```

<!-- gate: output -->
```text
pull request #3 open, head feature/oversized
```

The generator's page documents webhooks for GitHub and GitLab only, and lists
no Gitea webhook ([pull request generator][prgen]). So the ApplicationSet
finds a new pull request on its next poll, which is at most 20 seconds away in
this lab. With the default interval it would be up to 30 minutes. The script
waits for three Applications and for the first two Deployments, then lists the
Applications:

```bash
kubectl -n p07-07-argocd get applications -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
```

<!-- gate: output -->
```text
NAME        SYNC     HEALTH
preview-1   Synced   Healthy
preview-2   Synced   Healthy
preview-3   Synced   Progressing
```

Preview 3 is still `Progressing` at this point. Step 8 shows where it ends up.

Each pull request has its own namespace, and each enforces the `restricted`
Pod Security level:

```bash
kubectl get ns -l preview.guide/managed=true -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
NAME          STATUS   AGE   ENFORCE
p07-07-pr-1   Active   5s    restricted
p07-07-pr-2   Active   5s    restricted
p07-07-pr-3   Active   5s    restricted
```

Look inside the first namespace. It holds the Deployment, the quota, the
LimitRange and a default-deny NetworkPolicy:

```bash
kubectl -n p07-07-pr-1 get deploy,quota,limitrange,networkpolicy
```

<!-- gate: output -->
```text
NAME                  READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/web   1/1     1            1           4s

NAME                    REQUEST                                                          LIMIT                       AGE
resourcequota/preview   pods: 1/4, requests.cpu: 10m/200m, requests.memory: 64Mi/256Mi   limits.memory: 64Mi/512Mi   4s

NAME                 CREATED AT
limitrange/preview   2026-12-19T06:25:48Z

NAME                                           POD-SELECTOR   AGE
networkpolicy.networking.k8s.io/default-deny   <none>         4s
```

The quota is the reason the next step fails, so read its row closely. Preview
1 uses 1 Pod of 4, 10m of CPU requests out of 200m, 64Mi of memory requests
out of 256Mi, and 64Mi of memory limits out of 512Mi. Four Pods at 64Mi each
reach the Pod ceiling and the 256Mi request ceiling together. A quota on CPU or
memory means every new Pod must set requests or limits, or it is rejected
([resource quotas][quota]). The LimitRange supplies defaults for a Pod that
sets none.

The Deployment's annotations record where the preview came from. Preview 2
shows its branch and the commit it was built from:

```bash
kubectl -n p07-07-pr-2 get deploy web -o jsonpath='{.metadata.annotations.preview\.guide/branch} {.metadata.annotations.preview\.guide/head-sha}{"\n"}'
```

<!-- gate: output -->
```text
feature/footer 856a7133
```

<!-- gate: output -->
```text
check: PASS preview 1 and preview 2 each have a namespace labelled restricted and a Ready Deployment
```

### Part A, step 8 (deliberate): the oversized preview

This step shows a control refusing work, on purpose. Pull request 3 asks for
six replicas. Each Pod requests 64Mi of memory. The quota's hard limit is
`pods: 4`, and its `requests.memory` limit is 256Mi. So the namespace admits
four Pods and refuses the rest. The script waits 45 seconds before it reads
the state.

Read the quota first:

```bash
kubectl -n p07-07-pr-3 describe quota preview | sed -n '/Resource/,$p'
```

<!-- gate: output -->
```text
Resource         Used   Hard
--------         ----   ----
limits.memory    256Mi  512Mi
pods             4      4
requests.cpu     40m    200m
requests.memory  256Mi  256Mi
```

The Deployment has four ready replicas out of the six it asks for:

```bash
kubectl -n p07-07-pr-3 get deploy web
```

<!-- gate: output -->
```text
NAME   READY   UP-TO-DATE   AVAILABLE   AGE
web    4/6     4            4           50s
```

The ReplicaSet records why the other two are missing. The API server refused
the Pod, and the ReplicaSet controller recorded the message as a condition:

```bash
kubectl -n p07-07-pr-3 get rs -o jsonpath='{range .items[*]}{.status.conditions[*].message}{"\n"}{end}'
```

<!-- gate: output -->
```text
pods "web-9f8df5f7b-bflbf" is forbidden: exceeded quota: preview, requested: pods=1,requests.memory=64Mi, used: pods=4,requests.memory=256Mi, limited: pods=4,requests.memory=256Mi
```

Now the Application:

```bash
kubectl -n p07-07-argocd get application preview-3 -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
```

<!-- gate: output -->
```text
Synced Degraded
```

The Application is `Synced`, because the cluster matches what Git asks for.
It is `Degraded`, because the Deployment never reached its replica count. A
Deployment whose Progressing condition has the reason
`ProgressDeadlineExceeded` is Degraded to Argo CD ([health source][healthsrc],
[Deployments][k8sdeploy]). The lab did not print the Deployment's conditions, so
the 30 second deadline is the reading that fits, and the transcript does not
prove it.

The quota is the control, and the Degraded Application is its symptom.
Nothing in the preview can clear it. Raising the quota in the platform path,
after review, does.

The quota lives in the platform path, and that is where the control belongs.
Each generated Application reads its platform source from `main`, so a pull
request that edits `platform/preview-base/quota.yaml` on its own branch changes
nothing until the change is merged. The lab did not try that edit. The claim
rests on the `targetRevision: main` of the first source in the ApplicationSet.

The project is the weaker half. Its whitelist covers the whole Application, so
it allows a ResourceQuota, a LimitRange and a NetworkPolicy for the pull
request path as well as the platform path, because it cannot tell the two
sources apart, and its cluster-scoped whitelist names the Namespace kind for
the whole Application. NetworkPolicies add up, so a pull request that put an
allow-all policy under `deploy/` would sit beside the platform's default-deny
and open the namespace. A pull request that adds its own quota, LimitRange or
Namespace to `deploy/` was not tried either, and the lab makes no claim about
what Argo CD would do with any of them.

The fix that keeps the fence in the project is to split the preview in two.
One Application, from one ApplicationSet or project, reads `main` and may
create the Namespace, quota, LimitRange and NetworkPolicy. A second reads the
pull request's `head_sha` and whitelists only ServiceAccount, Deployment and
Service. The lab did not build or test that split. Until you do, put review
on both paths: require the platform team's approval for changes under
`platform/` with your Git server's review rules, protect `main`, and look at
the kinds a pull request adds under `deploy/`. The lab ran none of these.
They are the controls you still have to build.

### Part A, step 9: what a preview costs

A preview costs two things, and they are not the same number. The quota
reserves requests. The API server counts those requests against the
namespace's limit at admission, whether or not the Pod uses them. The node
measures working set, which is what the container's memory is using now. Read
both.

The quota first, one namespace at a time:

```bash
for n in 1 2 3; do printf 'pr-%s ' $n; kubectl -n p07-07-pr-$n get quota preview -o jsonpath='pods={.status.used.pods} requests.cpu={.status.used.requests\.cpu} requests.memory={.status.used.requests\.memory}{"\n"}'; done
```

<!-- gate: output -->
```text
pr-1 pods=1 requests.cpu=10m requests.memory=64Mi
pr-2 pods=2 requests.cpu=20m requests.memory=128Mi
pr-3 pods=4 requests.cpu=40m requests.memory=256Mi
```

Then the node. The lab reads the container runtime's stats through `crictl`
in the kind node and lists the working set of each container in a preview
namespace:

```bash
docker exec p07-07-a-control-plane crictl stats --output json | jq -r '.stats[] | select(.attributes.labels["io.kubernetes.pod.namespace"] | startswith("p07-07-pr-")) | [.attributes.labels["io.kubernetes.pod.namespace"], (.memory.workingSetBytes.value | tonumber / 1048576 | floor | tostring + " MiB")] | join(" ")' | sort
```

<!-- gate: output -->
```
p07-07-pr-1 6 MiB
p07-07-pr-2 5 MiB
p07-07-pr-2 6 MiB
p07-07-pr-3 6 MiB
p07-07-pr-3 6 MiB
p07-07-pr-3 6 MiB
p07-07-pr-3 6 MiB
```

Each Pod uses 5 or 6 MiB of working set. Each Pod reserves 64Mi of requests.
That gap is the point of the quota. The scheduler plans around the reserved
64Mi, not around the 5 or 6 MiB a Pod uses today.

The arithmetic is simple. At the ceiling, one preview reserves 256Mi of
requests, which is the namespace's `requests.memory` limit. Ten previews at
the ceiling reserve 2.5 GiB of requests, whatever they are using. That number
comes from the quota, not from a measurement of the node.

This lab measured memory and not money. It has no price per preview per day,
because none was measured, and the chapter gives none. To estimate a bill for
your own cluster, put your cost per GiB of node memory against the reserved
figure.

### Part A, step 10: close a pull request

When a pull request closes, its preview goes with it. Close pull request 1
through the Gitea API. The lab's `gt` helper sends the request, and the call
is an ordinary PATCH to the pulls endpoint:

```bash
gt PATCH /repos/preview-admin/shop/pulls/1 '{"state":"closed"}' | jq -r '"pull request #" + (.number|tostring) + " " + .state'
```

<!-- gate: output -->
```
pull request #1 closed
```

The ApplicationSet stops generating `preview-1` once the pull request is no
longer open, and the generator's next poll deletes the Application. The
finalizer makes Argo CD delete the Application's resources, the namespace
included, before the Application goes. The script waits for the namespace to
disappear, then lists what is left:

```bash
kubectl -n p07-07-argocd get applications -o name
```

<!-- gate: output -->
```text
application.argoproj.io/preview-2
application.argoproj.io/preview-3
```

And the namespaces:

```bash
kubectl get ns -l preview.guide/managed=true -o name
```

<!-- gate: output -->
```text
namespace/p07-07-pr-2
namespace/p07-07-pr-3
```

<!-- gate: output -->
```text
check: PASS closing pull request 1 removed its Application and its namespace, and pull request 2 is untouched
```

Pull request 1 is gone. Pull requests 2 and 3 are untouched, including the
oversized preview from step 8. Closing one pull request does not reach
across the others.

Part B of this lab moves a change through clusters in waves. For how a change
moves from one environment to the next, see
[15.04, multi-environment promotion](../15-day-to-day-production-ops/04-multi-environment-promotion.md).


### Part A, step 11: the reaper

Closing a pull request is the clean case. When someone closes it, the
generator drops the preview, Argo CD prunes it, and its namespace goes with
it. The harder case is a pull request nobody closes. It stays open, its
preview keeps running, and the cluster keeps paying for it. The reaper is a
CronJob that closes those pull requests.

It needs a definition of "stale" that the server can check. Here a pull
request is stale when nobody has updated it since a given time. Gitea's issues
API lists pull requests with `type=pulls`, filters them with `state=open`, and
takes `before=`, an RFC 3339 time that means "updated before". The parameters
are in [Gitea's API description][giteaapi], which is the main-branch spec. The
lab checked the behaviour on Gitea 1.27.0 by running the image.

The reaper runs the Gitea image from step 3. That image has curl and a busybox
`date` that takes `-d @SECONDS`. It has no jq, no Python and no kubectl, so
the script reads the JSON with `grep` and `cut` and calls the API with curl.
Save this manifest as `reaper.yaml`. It has two documents, the ServiceAccount
and then the CronJob. The Pod carries the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline) in full, and it runs as the
user and group of the Gitea image, 1000.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: reaper
  namespace: p07-07-gitea
automountServiceAccountToken: false
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: reaper
  namespace: p07-07-gitea
spec:
  schedule: "*/5 * * * *"
  suspend: true
  concurrencyPolicy: Forbid
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 120
      template:
        metadata:
          labels:
            app: reaper
        spec:
          restartPolicy: Never
          serviceAccountName: reaper
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: reaper
              image: docker.gitea.com/gitea:1.27.0-rootless@sha256:414ba5b2b1163480e9ed4213a989cd798579cfa88582a2359303273009b2b852
              command: ["/bin/sh", "-ec"]
              args:
                - |
                  before=$(date -u -d "@$(( $(date +%s) - TTL_SECONDS ))" +%Y-%m-%dT%H:%M:%SZ)
                  api=http://gitea-http.p07-07-gitea.svc.cluster.local.:3000/api/v1/repos/preview-admin/shop
                  echo "closing open pull requests not updated since $before"
                  nums=$(curl -fsS -H "Authorization: token $TOKEN" "$api/issues?type=pulls&state=open&before=$before&limit=50" | grep -o '"number":[0-9]*' | cut -d: -f2)
                  for n in $nums; do
                    curl -fsS -X PATCH -H "Authorization: token $TOKEN" -H 'Content-Type: application/json' -d '{"state":"closed"}' "$api/pulls/$n" >/dev/null && echo "closed #$n"
                  done
                  echo "done: $(echo $nums | wc -w) closed"
              env:
                - name: TTL_SECONDS
                  value: "150"
                - name: TOKEN
                  valueFrom:
                    secretKeyRef:
                      name: reaper-token
                      key: token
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
          volumes:
            - name: tmp
              emptyDir:
                sizeLimit: 8Mi
```

Each part of the CronJob does a specific job.

- `schedule: "*/5 * * * *"` runs the reaper every five minutes.
- `suspend: true` stops the schedule from firing, so the lab can run the job
  by hand and read its log. Remove it for a reaper that runs on its own. The
  lab did not watch a scheduled run.
- `concurrencyPolicy: Forbid` skips a new run while the last one is still
  going, so two runs do not work on the same pull requests at once.
- `activeDeadlineSeconds: 120` ends a run that hangs. `backoffLimit: 0` stops
  Kubernetes from retrying a failed run.
- `limit=50` caps one run at 50 pull requests. A larger backlog is cleared over
  several runs.
- `TTL_SECONDS` is the age, in seconds, after which an untouched pull request
  is stale. The lab sets it to `150` so the run in this chapter fits in
  minutes. A production value is a team decision. Choose it with the people
  who own the previews, because a short TTL closes pull requests that are
  still in use.
- The API host name ends in a dot. A trailing dot makes the name absolute, so
  the resolver does not walk the search domains first. On the runner, Docker
  copies the VM's search domain into the nodes, and curl on musl reported
  "Could not resolve host" for a name that CoreDNS would have answered. The
  header of `.github/scripts/lab-runner/dns-check.sh` in the repository
  explains the cause. The dot is harmless on a machine without that problem.

The reaper has no Kubernetes permissions. The manifest creates no Role and no
RoleBinding for its ServiceAccount, and `automountServiceAccountToken: false`
on both the ServiceAccount and the Pod means no token is mounted. The only
credential is the Gitea token from step 4, held in a Secret named
`reaper-token` that the script creates before it applies the manifest. That
token carries `write:repository` and `write:issue`, and nothing else. The
reaper can close pull requests. It cannot touch the cluster.

That split is the point of the design. Deleting a namespace is Argo CD's job.
The reaper closes the pull request. The pull request generator then drops it
on a later requeue, because the [generator page][prgen]
lists no Gitea webhook and Gitea relies on polling. The ApplicationSet
template sets the finalizer `resources-finalizer.argocd.argoproj.io`, so
Argo CD deletes the Application's resources, the namespace included. A plain
`kubectl delete` does not add that finalizer, so the template has to set it.
The [application deletion page][appdel] describes the cascade.

A reaper that could delete namespaces would hold a cluster-wide key inside a
CronJob. Anyone who could read the reaper's token would hold that key too.
Scoping the reaper to Gitea keeps the blast radius at one repository.

Create the Secret and apply the manifest. The script hides the Secret's
output.

```bash
kubectl -n p07-07-gitea create secret generic reaper-token --from-literal=token="$REAPER_TOKEN"
kubectl apply -f reaper.yaml
```

<!-- gate: output -->
```text
serviceaccount/reaper created
cronjob.batch/reaper created
```

The script then sleeps 150 seconds, so that pull requests 2 and 3 are past the
TTL, and opens a fresh pull request with `open_pr` from step 5.

```bash
open_pr feature/fresh 1 'pr 4: opened just now'
```

<!-- gate: output -->
```text
pull request #4 open, head feature/fresh
```

The fresh pull request is opened just before the run, so it is inside the
TTL, and the reaper should leave it alone. Run the reaper once by hand instead
of waiting for the schedule.

```bash
kubectl -n p07-07-gitea create job --from=cronjob/reaper reaper-now
kubectl -n p07-07-gitea wait --for=condition=complete job/reaper-now --timeout=120s
kubectl -n p07-07-gitea logs job/reaper-now
```

<!-- gate: output -->
```text
job.batch/reaper-now created
```

<!-- gate: output -->
```text
job.batch/reaper-now condition met
```

<!-- gate: output -->
```text
closing open pull requests not updated since 2026-12-19T06:26:54Z
closed #3
closed #2
done: 2 closed
```

The log gives the cutoff time, the pull requests it closed and the total. The
script does not sort the list, so the API's order shows here: pull request 3
was closed before pull request 2.

Now check the state of every pull request and the namespaces that are left.
The script first waits, up to four minutes, for the namespaces of pull
requests 2 and 3 to go, and then up to three minutes for the namespace of
pull request 4 to appear.

```bash
gt GET '/repos/preview-admin/shop/pulls?state=all' | jq -r '.[] | "#" + (.number|tostring) + " " + .state' | sort
kubectl get ns -l preview.guide/managed=true -o name
```

<!-- gate: output -->
```text
#1 closed
#2 closed
#3 closed
#4 open
```

<!-- gate: output -->
```text
namespace/p07-07-pr-4
```

<!-- gate: output -->
```text
check: PASS the reaper closed the stale pull requests and kept the fresh one
```

Pull request 1 was closed in step 10, and pull requests 2 and 3 are closed
now. Pull request 4 is open, and its namespace is the only preview left. A
pull request touched inside the TTL is not stale, and the reaper leaves it
alone.

### Part A, step 12 (deliberate): a Git server the allow-list does not name

The Argo CD allow-list was set in step 6 to the Gitea address on port 3000.
This step points a generator at a different port on the same host, on
purpose, to see what the controller does with it. The second ApplicationSet
uses port 3001, which the allow-list does not name.

The allow-list is `applicationsetcontroller.allowed.scm.providers` in
`argocd-cmd-params-cm`, and [the Argo CD page][scmallow] documents it. The
`api` URL of a generator must match an entry in the list, protocol included.
A provider with no custom `api` is implicitly allowed, so the list matters
where a generator names its own server. A Gitea generator always does. If the
list is empty or unset, the controller allows every `api` URL, and this step
would show no refusal. The lab did not run that case (step 6 gives the source).

The script saves the manifest below as `appset-evil.yaml`, an
`argoproj.io/v1alpha1` ApplicationSet named `not-on-the-list` in
`p07-07-argocd`. It is deliberately wrong. Here is its `spec`.

```yaml
# appset-evil.yaml, the spec
spec:
  goTemplate: true
  generators:
    - pullRequest:
        gitea:
          owner: preview-admin
          repo: shop
          api: "http://gitea-http.p07-07-gitea.svc.cluster.local:3001/"
        requeueAfterSeconds: 20
  template:
    metadata:
      name: 'evil-{{.number}}'
    spec:
      project: previews
      source:
        repoURL: "http://gitea-http.p07-07-gitea.svc.cluster.local:3000/preview-admin/shop.git"
        targetRevision: main
        path: deploy
      destination:
        server: "https://kubernetes.default.svc"
        namespace: p07-07-pr-evil
```

Apply it, then read the status conditions and count the Applications it made.

```bash
kubectl apply -f appset-evil.yaml
kubectl -n p07-07-argocd get applicationset not-on-the-list -o jsonpath='{range .status.conditions[*]}{.type}={.status}: {.message}{"\n"}{end}'
kubectl -n p07-07-argocd get applications -o name | grep -c evil
```

<!-- gate: output -->
```text
applicationset.argoproj.io/not-on-the-list created
```

<!-- gate: output -->
```text
ErrorOccurred=True: failed to select pull request service provider: scm provider not allowed: scm provider "http://gitea-http.p07-07-gitea.svc.cluster.local:3001/" not allowed, must use one of the following: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/
ParametersGenerated=False: failed to select pull request service provider: scm provider not allowed: scm provider "http://gitea-http.p07-07-gitea.svc.cluster.local:3001/" not allowed, must use one of the following: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/
ResourcesUpToDate=False: failed to select pull request service provider: scm provider not allowed: scm provider "http://gitea-http.p07-07-gitea.svc.cluster.local:3001/" not allowed, must use one of the following: http://gitea-http.p07-07-gitea.svc.cluster.local:3000/
```

<!-- gate: output -->
```text
0
```

<!-- gate: output -->
```text
check: PASS the disallowed API URL gave an error condition and no Application
```

The controller records the refusal as an error condition on the ApplicationSet.
All three conditions carry the same message. It names the address that was
refused and the address that is allowed. `ParametersGenerated=False` means no
parameters were produced for the generator, and the count is `0`, so no
Application exists for it.

### Part A, steps 13 and 14: the footprint and the cleanup

Measure what Part A costs to run, with one preview left. The first command
reads the memory the kind node uses, from Docker. The second reads the kernel's
memory pressure.

```bash
names=$(docker ps --format '{{.Names}}' | grep '^p07-07-' | tr '\n' ' ')
[ -n "$names" ] && docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $names
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
NAME                     MEM USAGE / LIMIT     CPU %
p07-07-a-control-plane   1.292GiB / 15.33GiB   8.77%
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=6936
full avg10=0.00 avg60=0.00 avg300=0.00 total=6523
```

The single node used 1.292 GiB. The `LIMIT` column is the limit that
`docker stats` reports for the container, not a figure this chapter asks you
to meet. The pressure file exists on Linux only, so read it on the machine
that runs Docker, a Linux host or VM. Every average reads `0.00`, which means
the node was not stalled for memory over the windows shown. That is the number
to watch. Part B measures the same way, in step 25.

Now delete the cluster. Part B creates its own clusters.

```bash
kind delete cluster --name p07-07-a
```

<!-- gate: output -->
```text
Deleting cluster "p07-07-a" ...
Deleted nodes: ["p07-07-a-control-plane"]
```

Chapter [08.04, multi-tenancy and namespaces][t0804] covers tenancy, and it
names vCluster as one way to give a tenant its own control plane. This chapter
does not run vCluster, and a preview here is a namespace.


### Part B, steps 15 to 17: two clusters, the hub and the registration

Part A is finished and deleted before Part B starts. The lab runs one part at
a time, so the machine holds at most the two clusters of Part B, about 1.8 GiB
by the measurement of step 25.

Part B uses two kind clusters, `p07-07-hub` and `p07-07-b`. Each has one
control-plane node and the config of step 2 with its own name. Both sit on
the Docker network `kind`, which lets Argo CD on the hub reach cluster b by
its node name.

The hub is also wave 1, the canary. That is a lab choice that keeps the lab to
two clusters. In production the canary is a separate, low-risk cluster, so a
bad change lands somewhere that does not run the control plane of the fleet.

**Step 15: two clusters.** Create the hub, then cluster b. Each command
prints its own context line.

```bash
kind create cluster --config kind-p07-07-hub.yaml
```

<!-- gate: output -->
```text
Creating cluster "p07-07-hub" ...
Set kubectl context to "kind-p07-07-hub"
kubectl context: kind-p07-07-hub
```

```bash
kind create cluster --config kind-p07-07-b.yaml
```

<!-- gate: output -->
```text
Creating cluster "p07-07-b" ...
Set kubectl context to "kind-p07-07-b"
kubectl context: kind-p07-07-b
```

Check that both node containers are on the `kind` network. The filter keeps
only the names that start with `p07-07-`.

```bash
docker network inspect kind -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | grep '^p07-07-' | sort
```

<!-- gate: output -->
```text
p07-07-b-control-plane
p07-07-hub-control-plane
```

Those node names are the addresses Argo CD uses. The hub reaches cluster b at
`https://p07-07-b-control-plane:6443`, and that works only because both
containers share the `kind` network.

kind makes the last cluster it created the current context, so the context is
now `kind-p07-07-b`. Switch back to the hub. The script does this without
printing, and every `kubectl` without `--context` in the rest of Part B reads
the hub.

```bash
kubectl config use-context kind-p07-07-hub
```

**Step 16: the hub.** The hub runs Argo CD 3.5.6 from the same chart and the
same values as Part A, with two differences. There is no allow-list, because
this part has no pull request generator. And one extra values file narrows the
kinds Argo CD tracks. Argo CD lists every resource kind it can discover in a
cluster. The token for cluster b, built in step 17, can read four kinds in one
namespace, so Argo CD must be told to track those four and no others. A
cluster that was not narrowed this way showed `Unknown` with
`configmaps is forbidden`. Save the file as `inclusions.yaml`.

```yaml
configs:
  cm:
    resource.inclusions: |
      - {apiGroups: [""], kinds: [ServiceAccount, Pod]}
      - {apiGroups: [apps], kinds: [Deployment, ReplicaSet]}
```

The chart is pulled and checked against its digest exactly as in step 6. The
hub's namespaces come first, and the script applies them without printing.
They carry the same labels as the two namespaces of step 3, and there are
three of them: `p07-07-argocd`, `p07-07-git` and `p07-07-app`, saved as
`namespaces-b.yaml`:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-argocd
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-git
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
```

```bash
kubectl apply -f namespaces-b.yaml
helm pull oci://ghcr.io/argoproj/argo-helm/argo-cd --version 10.11.6 -d charts 2>&1 | tee pull.out | tail -2
grep -q "Digest: $ARGO_CHART_DIGEST" pull.out || { echo "MISMATCH, do not install"; exit 1; }
helm install argocd charts/argo-cd-10.11.6.tgz -n p07-07-argocd -f argo-values.yaml -f inclusions.yaml --kube-context kind-p07-07-hub --wait --timeout 8m | head -3
```

<!-- gate: output -->
```text
Pulled: ghcr.io/argoproj/argo-helm/argo-cd:10.11.6
Digest: sha256:90f462a0695121f65a71cd053619f80023b4efef6bc211f750ffcaaa1628b5b6
NAME: argocd
LAST DEPLOYED: Sat Dec 19 06:30:01 2026
NAMESPACE: p07-07-argocd
```

The fleet repository is served by a Pod in the hub, not by a hosted Git
service. The Pod runs `git daemon` from the Argo CD image, which holds a `git`
binary. [07.04](04-gitops-argocd.md) uses the same device in its signed-commit
step. The daemon serves fetches and nothing else: the [git-daemon
manual][gitdaemon] says `receive-pack` is off by default, because the protocol
has no authentication. So the script cannot push to it, and copies the
repository in instead (the `release` helper below). A ServiceAccount, a
Deployment, a Service and two NetworkPolicies make it. Save them as
`gitd.yaml`. The default-deny policy comes first, and the second one lets only
the Argo CD repo server in.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: gitd
  namespace: p07-07-git
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: gitd
  namespace: p07-07-git
spec:
  replicas: 1
  selector:
    matchLabels:
      app: gitd
  template:
    metadata:
      labels:
        app: gitd
    spec:
      serviceAccountName: gitd
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: gitd
          image: quay.io/argoproj/argocd@sha256:8e5cc5bb008df8a09dba439462e58c94c55b7735888d3ebde0c25fc05e4e5335 # v3.5.6
          command: ["git"]
          args: ["daemon", "--verbose", "--export-all", "--reuseaddr", "--listen=0.0.0.0", "--port=9418", "--base-path=/srv/git", "/srv/git"]
          env:
            - name: HOME
              value: /tmp
          ports:
            - name: git
              containerPort: 9418
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 10m
              memory: 32Mi
            limits:
              memory: 128Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: repos
              mountPath: /srv/git
      volumes:
        - name: tmp
          emptyDir: {}
        - name: repos
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: gitd
  namespace: p07-07-git
spec:
  selector:
    app: gitd
  ports:
    - name: git
      port: 9418
      targetPort: git
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p07-07-git
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-repo-server
  namespace: p07-07-git
spec:
  podSelector:
    matchLabels:
      app: gitd
  policyTypes:
    - Ingress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p07-07-argocd
          podSelector:
            matchLabels:
              app.kubernetes.io/name: argocd-repo-server
      ports:
        - protocol: TCP
          port: 9418
```

```bash
kubectl apply -f gitd.yaml
```

<!-- gate: output -->
```text
serviceaccount/gitd created
deployment.apps/gitd created
service/gitd created
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-repo-server created
```

```bash
kubectl -n p07-07-git rollout status deploy/gitd --timeout=240s
```

<!-- gate: output -->
```text
Waiting for deployment "gitd" rollout to finish: 0 of 1 updated replicas are available...
deployment "gitd" successfully rolled out
```

The progressive syncs flag is still at its default, and it reads as empty:

```bash
echo "progressive syncs flag: [$(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.progressive\.syncs}')]"
```

<!-- gate: output -->
```text
progressive syncs flag: []
```

The fleet repository holds one file, `deploy/app.yaml`: a ServiceAccount and a
Deployment named `web`. The `release` helper writes it for each release and
commits it. It then copies the bare repository into the Git server Pod. Every
commit changes the `release` label on the Pod template, so a rollout always has
a visible change to roll out, and the probe port is the one argument that makes
a release good or bad. `web_yaml` is the function of step 5, and `$work` is the
script's temporary directory.

```bash
release() {
  web_yaml 1 "$1" "$2" 16Mi > fleet/deploy/app.yaml
  git -C fleet add -A && git -C fleet -c user.name=lab -c user.email=lab@example.invalid commit -q -m "$3"
  [ -d "$work/srv/fleet.git" ] || git init -q --bare -b main "$work/srv/fleet.git"
  git -C fleet push -q "$work/srv/fleet.git" main
  tar -C "$work/srv" -cf - fleet.git | kubectl -n p07-07-git exec -i deploy/gitd -- sh -c 'rm -rf /srv/git/fleet.git && tar -xf - -C /srv/git'
  git -C fleet log --format='%h %s' -1
}
```

The first release, with its probe on port 8080, writes this file. It carries
no namespace, because the Application's destination supplies it. The baseline
is as in Part A, with a smaller memory request.

```yaml
# fleet/deploy/app.yaml, release v1
apiVersion: v1
kind: ServiceAccount
metadata:
  name: web
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 1
  progressDeadlineSeconds: 30
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
        release: v1
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:352a050380078cb2a1c246357a0dfa2fcf243ee416b92ff28b44a01d1b4b0294 # 2.56
          args: ["netexec", "--http-port=8080", "--udp-port=8081"]
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /hostname
              port: 8080
            periodSeconds: 3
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
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 16Mi
```

```bash
release v1 8080 'release v1'
```

<!-- gate: output -->
```text
7af6b93 release v1
```

**Step 17: register cluster b, with a token that works in one namespace.**
Argo CD keeps each cluster in a Secret with the label
`argocd.argoproj.io/secret-type: cluster` and the fields that name the
cluster, its server, the namespaces it may write to and its credentials. The
[declarative setup page][decl] lists them, and [11.06][c1106] does the same
with a hand-written Secret.

Cluster b is registered by its name on the Docker network,
`https://p07-07-b-control-plane:6443`, so the Secret does not use an address
from the host. The Secret holds a bearer token, and the token's ServiceAccount
is `argocd-deployer`. It can write ServiceAccounts and Deployments in one
namespace and read Pods and ReplicaSets there. The Role covers exactly the
four kinds of `inclusions.yaml`, and the namespace carries the `restricted`
labels. The script applies this file to cluster b, silently, as `b-rbac.yaml`.
The Role is a namespaced object, so it grants nothing outside `p07-07-app`
([Kubernetes RBAC][rbac]). The lab did not try the token against another
namespace, so that limit is cited and not shown.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-07-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-deployer
  namespace: p07-07-app
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: argocd-deployer
  namespace: p07-07-app
rules:
  - apiGroups: [""]
    resources: ["serviceaccounts"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["apps"]
    resources: ["replicasets"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-deployer
  namespace: p07-07-app
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: argocd-deployer
subjects:
  - kind: ServiceAccount
    name: argocd-deployer
    namespace: p07-07-app
```

The token and the cluster's CA go into shell variables and from there into the
Secret file. Nothing prints them, and the transcript shows neither. The token
lasts three hours, so the lab has to finish inside that time. A fleet that
stays registered needs a rotation plan for this credential, and
[11.06](../11-advanced-production-patterns/06-multi-cluster-and-fleet.md)
covers the hub as the target.

```bash
kubectl --context kind-p07-07-b apply -f b-rbac.yaml
BTOKEN=$(kubectl --context kind-p07-07-b -n p07-07-app create token argocd-deployer --duration=3h)
BCA=$(kubectl --context kind-p07-07-b config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
```

The cluster Secret for b names its namespace, sets `clusterResources` to
`"false"` so Argo CD cannot create cluster-scoped objects there, and carries
the wave label `rest`. The hub's own Secret has the server
`https://kubernetes.default.svc`, the wave label `canary`, and the same two
limits. The declarative setup page does not describe customising the
in-cluster entry this way. The lab shows that the entry takes the label, so
this is a tested choice and not a documented one.

The AppProject `fleet` allows two destinations, the hub and cluster b, each
with one namespace. Its `clusterResourceWhitelist` is empty, so no
cluster-scoped kind can come through it, and only ServiceAccounts and
Deployments are allowed in the namespace.

The ApplicationSet makes one Application per cluster Secret that has the label
`fleet.guide/wave`, using the cluster generator that [11.06][c1106] teaches.
Its strategy is `RollingSync` with two steps. Step 1 selects the Applications
labelled `canary`, which is the hub. Step 2 selects the ones labelled `rest`,
which is cluster b. The steps select by Application label and not by generator
field, so the template copies the wave from the cluster Secret into the
Application's labels. Unlike the preview set, this template has no cascading
finalizer, so deleting an Application would leave its workload in the cluster.
The lab deletes the clusters instead. Save all four objects as
`fleet-argo.yaml`. The two Secrets and the AppProject come first.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cluster-hub
  namespace: p07-07-argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    fleet.guide/wave: canary
stringData:
  name: hub
  server: https://kubernetes.default.svc
  config: '{"tlsClientConfig":{"insecure":false}}'
  namespaces: p07-07-app
  clusterResources: "false"
---
apiVersion: v1
kind: Secret
metadata:
  name: cluster-b
  namespace: p07-07-argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    fleet.guide/wave: rest
stringData:
  name: b
  server: https://p07-07-b-control-plane:6443
  namespaces: p07-07-app
  clusterResources: "false"
  config: '{"bearerToken":"<the BTOKEN value>","tlsClientConfig":{"caData":"<the BCA value>"}}'
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: fleet
  namespace: p07-07-argocd
spec:
  sourceRepos:
    - git://gitd.p07-07-git.svc.cluster.local/fleet.git
  destinations:
    - server: https://kubernetes.default.svc
      namespace: p07-07-app
    - server: https://p07-07-b-control-plane:6443
      namespace: p07-07-app
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
    - group: ""
      kind: ServiceAccount
    - group: apps
      kind: Deployment
```

The ApplicationSet follows in the same file: an `argoproj.io/v1alpha1`
ApplicationSet named `fleet` in `p07-07-argocd`. Here is its `spec`.

```yaml
# fleet-argo.yaml, the spec of the ApplicationSet
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - clusters:
        selector:
          matchExpressions:
            - key: fleet.guide/wave
              operator: Exists
  strategy:
    type: RollingSync
    rollingSync:
      steps:
        - matchExpressions:
            - key: wave
              operator: In
              values: [canary]
        - matchExpressions:
            - key: wave
              operator: In
              values: [rest]
  template:
    metadata:
      name: 'web-{{.name}}'
      labels:
        wave: '{{index .metadata.labels "fleet.guide/wave"}}'
    spec:
      project: fleet
      source:
        repoURL: git://gitd.p07-07-git.svc.cluster.local/fleet.git
        targetRevision: main
        path: deploy
      destination:
        server: '{{.server}}'
        namespace: p07-07-app
```

Apply the file. The lab pipes the output through `sed` to drop `created`, so
the transcript shows four names. It then lists the cluster Secrets with their
wave labels. The `DATA` column shows five keys in each Secret: name, server,
config, namespaces and clusterResources.

```bash
kubectl apply -f fleet-argo.yaml | sed 's/ created$//'
```

<!-- gate: output -->
```text
secret/cluster-hub
secret/cluster-b
appproject.argoproj.io/fleet
applicationset.argoproj.io/fleet
```

```bash
kubectl -n p07-07-argocd get secrets -l argocd.argoproj.io/secret-type=cluster -L fleet.guide/wave
```

<!-- gate: output -->
```text
NAME          TYPE     DATA   AGE   WAVE
cluster-b     Opaque   5      0s    rest
cluster-hub   Opaque   5      0s    canary
```

Both clusters are registered and labelled. The next two steps show what
happens when the strategy is set and the controller flag is off, and then when
the flag is turned on.

### Part B, steps 18 and 19 (deliberate): the flag off, then on

The lab reads the fleet through a handful of shell functions. `apps` lists
the Applications with their wave. `waves` prints the ApplicationSet's own view
of each Application, from `status.applicationStatus`. `state` joins both with
the release each cluster runs, `ops` prints when each Application's last sync
operation started and finished, and `track` prints `state` each time it
changes. The script also asks Argo CD to re-read Git after each commit, with a
hard refresh, so a step does not wait for the 60 second reconciliation timer.
A refresh syncs nothing.

```bash
apps() { kubectl -n p07-07-argocd get applications -o custom-columns=NAME:.metadata.name,WAVE:.metadata.labels.wave,SYNC:.status.sync.status,HEALTH:.status.health.status; }
waves() { kubectl -n p07-07-argocd get applicationset fleet -o jsonpath='{range .status.applicationStatus[*]}{.application}={.status} {end}'; }
app_state() { kubectl -n p07-07-argocd get application "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null; }
rel() { kubectl --context kind-p07-07-$1 -n p07-07-app get deploy web -o jsonpath='{.spec.template.metadata.labels.release}' 2>/dev/null; }
state() { echo "hub=$(app_state web-hub) b=$(app_state web-b) set: $(waves) live: hub=$(rel hub) b=$(rel b)"; }
hardrefresh() { kubectl -n p07-07-argocd annotate applications --all argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1; }
ops() { kubectl -n p07-07-argocd get applications -o custom-columns=NAME:.metadata.name,WAVE:.metadata.labels.wave,STARTED:.status.operationState.startedAt,FINISHED:.status.operationState.finishedAt; }
track() {
  local t0=$SECONDS last="" cur
  while [ $((SECONDS-t0)) -lt "$1" ]; do
    cur=$(state)
    [ "$cur" != "$last" ] && printf 't=%3ss %s\n' $((SECONDS-t0)) "$cur" && last=$cur
    eval "$2" >/dev/null 2>&1 && break
    sleep 3
  done
  echo
}
```

Step 18 is deliberate. The ApplicationSet has `RollingSync` in its spec, but
progressive syncs is not enabled in the controller. The script waits 45
seconds after the apply, then reads the Applications:

```bash
apps
```

<!-- gate: output -->
```text
NAME      WAVE     SYNC        HEALTH
web-b     rest     OutOfSync   Missing
web-hub   canary   OutOfSync   Missing
```

Both Applications exist, and both are `OutOfSync` and `Missing`. Nothing has
been synced and nothing has been ordered. The `waves` status on the
ApplicationSet, the controller's own view, is empty: the command prints an
empty line.

```bash
waves; echo
```

```bash
kubectl -n p07-07-argocd get applicationset fleet -o jsonpath='{.spec.strategy.type}'; echo
```

<!-- gate: output -->
```text
RollingSync
```

The strategy is in the object, and the controller does not read it. A field
that is set and not read looks the same in the spec as a working one. Check
the controller's status, not the spec, before you trust an ordering rule.

Step 19 turns the flag on, one of the three ways listed under the mental
model. This lab sets the `argocd-cmd-params-cm` key through the chart. The
`helm upgrade` uses `--reuse-values`, so only that key changes.

```bash
helm upgrade argocd charts/argo-cd-10.11.6.tgz -n p07-07-argocd --reuse-values --set-string 'configs.params.applicationsetcontroller\.enable\.progressive\.syncs=true' --wait --timeout 8m | head -2
```

<!-- gate: output -->
```text
Release "argocd" has been upgraded. Happy Helming!
NAME: argocd
```

```bash
echo "progressive syncs flag: [$(kubectl -n p07-07-argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.applicationsetcontroller\.enable\.progressive\.syncs}')]"
```

<!-- gate: output -->
```text
progressive syncs flag: [true]
```

The lab then restarts the ApplicationSet controller, so that it starts with
the new value. The lab did not test whether the restart is needed.

```bash
kubectl -n p07-07-argocd rollout restart deploy/argocd-applicationset-controller
```

<!-- gate: output -->
```text
deployment.apps/argocd-applicationset-controller restarted
```

```bash
kubectl -n p07-07-argocd rollout status deploy/argocd-applicationset-controller --timeout=180s
```

<!-- gate: output -->
```text
Waiting for deployment "argocd-applicationset-controller" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "argocd-applicationset-controller" rollout to finish: 1 old replicas are pending termination...
deployment "argocd-applicationset-controller" successfully rolled out
```

### Part B, step 20: the first rollout

No sync is run by hand. After the restart the script hard-refreshes the
Applications, and the controller starts the first rollout itself. Wave 1 is
the hub, the canary. Wave 2 is cluster b, and it starts only when the hub's
Application is Healthy. The script runs `track` until both are `Synced` and
`Healthy`. By the time the first line prints, the rollout is finished.

<!-- gate: output -->
```text
t=  0s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v1 b=v1
```

The order is in the `ops` output. The hub's operation started at
`2026-12-19T06:31:27Z` and finished at `06:31:27Z`. Cluster b's started at
`06:31:29Z`, two seconds after the hub's finished.

```bash
ops
```

<!-- gate: output -->
```text
NAME      WAVE     STARTED                FINISHED
web-b     rest     2026-12-19T06:31:29Z   2026-12-19T06:31:29Z
web-hub   canary   2026-12-19T06:31:27Z   2026-12-19T06:31:27Z
```

<!-- gate: output -->
```text
check: PASS both Applications are Synced and Healthy and both clusters run v1
```

Both Applications are `Synced` and `Healthy`, and both clusters serve release
`v1`. The [progressive syncs page][progsync] is the reference for the rules
that govern this rollout, and the mental model section lists the three that
matter: autosync is off, an unmatched Application is skipped, and sync windows
and retry settings still apply. In this fleet every cluster carries a wave
label, so none is left out.


### Part B, step 21: a good change

Step 21 is the control case. Release v2 changes the web app and nothing in
it is wrong. The run shows the order the strategy uses: the hub is the
canary and goes first, and cluster b is the rest and waits for the hub to
be Healthy.

The `release` helper from step 16 commits the new version and copies it into
the Git server Pod. The script then hard-refreshes the Applications and runs
`track`, which prints the state each time it changes. Run it for v2:

```bash
release v2 8080 'release v2'
```

<!-- gate: output -->
```text
20d41e6 release v2

t=  0s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v1 b=v1
t=  3s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v2 b=v2
```

At t=0s both clusters still run v1, and both Applications are Healthy. At
t=3s both are Healthy on v2. The `track` helper prints a line only when the
state changes, so the moment between the two lines is not in the transcript.
The `ops` helper prints when each Application started its sync, and that is
where the order shows:

```bash
ops
```

<!-- gate: output -->
```text
NAME      WAVE     STARTED                FINISHED
web-b     rest     2026-12-19T06:31:43Z   2026-12-19T06:31:43Z
web-hub   canary   2026-12-19T06:31:42Z   2026-12-19T06:31:42Z
```

The canary's sync started at 06:31:42 and cluster b's at 06:31:43. This step
shows the order and does not show a soak. The two starts are one second apart,
so the run is not a test of how long a canary should wait.

<!-- gate: output -->
```text
check: PASS release v2 reached the hub first and then cluster b
```

### Part B, step 22 (deliberate): a bad change, held at the canary

This step is deliberate. Release v3 points the readiness probe at port 8081.
Nothing listens there, so the new Pod never becomes Ready. The run checks that
the strategy holds wave 2 when wave 1 fails. The script hard-refreshes, tracks
until the hub is Degraded, then waits another 45 seconds before it reads the
state below.

```bash
release v3 8081 'release v3: a readiness probe on a port nothing listens on'
```

<!-- gate: output -->
```text
d4511e2 release v3: a readiness probe on a port nothing listens on

t=  0s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v2 b=v2
t=  3s hub=Synced/Progressing b=OutOfSync/Healthy set: web-b=Waiting web-hub=Progressing  live: hub=v3 b=v2
t= 32s hub=Synced/Degraded b=OutOfSync/Healthy set: web-b=Waiting web-hub=Progressing  live: hub=v3 b=v2
```

At t=3s the hub is Synced and Progressing on v3, and cluster b is OutOfSync
and still on v2. RollingSync turns autosync off for every Application it
generates, so b does not follow the new commit on its own. The strategy moves
b only after wave 1 is Healthy, and wave 1 is not.

At t=32s, about the 30 seconds of `progressDeadlineSeconds` later, the hub
reads Synced/Degraded. Argo CD reports a Deployment as Degraded once its
Progressing condition has the reason `ProgressDeadlineExceeded`, which
Kubernetes sets when the Deployment does not finish its rollout within the
deadline. The rule is in the gitops-engine [health source][healthsrc], lines
39 to 43 of the file at the v3.5.6 tag, which is the code the lab ran. The
[Deployment page][k8sdeploy] describes the condition and the field.

The `apps` helper shows the two Applications side by side:

```bash
apps
```

<!-- gate: output -->
```text
NAME      WAVE     SYNC        HEALTH
web-b     rest     OutOfSync   Healthy
web-hub   canary   Synced      Degraded
```

Wave 2 is held. The progressive syncs page says: "All Applications in each
group must become Healthy before the ApplicationSet controller will proceed to
update the next group." The canary is Degraded, so b stays on v2 and stays
OutOfSync. Nothing in this run changed b.

The `waves` helper prints the set's own view of each Application, and `ops`
prints the start times. The hub's operation started at 06:31:46 for v3, and
b's last operation is still the one for v2:

```bash
waves; echo
```

<!-- gate: output -->
```text
web-b=Waiting web-hub=Progressing 
```

```bash
ops
```

<!-- gate: output -->
```text
NAME      WAVE     STARTED                FINISHED
web-b     rest     2026-12-19T06:31:43Z   2026-12-19T06:31:43Z
web-hub   canary   2026-12-19T06:31:46Z   2026-12-19T06:31:46Z
```

The live release on each cluster shows the same split:

```bash
echo "live release: hub=$(rel hub) b=$(rel b)"
```

<!-- gate: output -->
```text
live release: hub=v3 b=v2
```

The old Pod keeps serving. The canary's Deployment has two Pods: the old one,
still 1/1 Running, and the new one, Running but 0/1 because its readiness
probe fails. Cluster b's Deployment is untouched. The first command reads the
hub, the current context since step 15, and the second reads b.

```bash
kubectl -n p07-07-app get pods --no-headers
```

<!-- gate: output -->
```text
web-688958dcb7-l4fpt   1/1   Running   0     81s
web-6cc8b744c9-ldv5z   0/1   Running   0     77s
```

```bash
kubectl --context kind-p07-07-b -n p07-07-app get deploy web --no-headers
```

<!-- gate: output -->
```text
web   1/1   1     1     94s
```

<!-- gate: output -->
```text
check: PASS the canary is Degraded on v3 and cluster b is still on v2
```

The lab watched this hold for about 80 seconds and no longer. The progressive
syncs page says the strategy waits for Healthy. It does not say what happens
to a wave that stays Degraded for a long time, so this section does not claim
the hold lasts for good. What the run shows is that wave 2 did not start while
wave 1 was Degraded.

### Part B, step 23: the way back is a commit

The strategy did not undo the canary. The hub stayed on v3 after it went
Degraded, and nothing rolled it back. The progressive syncs page describes no
rollback, and this run agrees with it. The way back is a commit that puts the
last good manifests into Git.

The lab makes that commit with the same helper. It writes the v2 files back
and commits them under the message `revert release v3`. In your own repository
`git revert` on the bad commit makes an equivalent commit.

```bash
release v2 8080 'revert release v3'
```

<!-- gate: output -->
```text
6f2f0e4 revert release v3

t=  0s hub=Synced/Degraded b=OutOfSync/Healthy set: web-b=Waiting web-hub=Progressing  live: hub=v3 b=v2
t=  3s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v2 b=v2
```

At t=3s the hub is Synced and Healthy on v2. Cluster b reads Synced and
Healthy as well, and no sync was run on it. It was running v2 all along, so
once Git said v2 again there was nothing for b to change.

<!-- gate: output -->
```text
check: PASS the revert commit brought the canary back to v2, Healthy, and cluster b needed no sync
```

Other ways back exist, such as pinning an Application to the last good
commit or syncing one Application by hand. The lab ran neither, and the
"Cited, not run" section says what the Argo CD pages say about them.

For the rollback steps in day-to-day operations, see
[15.07](../15-day-to-day-production-ops/07-rollback-playbook.md).
How the Argo CD sync and health states work is in
[07.04, GitOps with Argo CD](04-gitops-argocd.md).

### Part B, step 24 (deliberate): a change that fails in wave 2

Step 24 uses a failure that is not in Git. The lab creates a quota of one Pod
in cluster b, by hand, and Git knows nothing about it. The next commit is good
everywhere in Git, so the same change passes on the canary and fails on b.
A hand-made object of this kind is how a real cluster drifts from its
siblings.

```bash
kubectl --context kind-p07-07-b -n p07-07-app create quota only-one-pod --hard=pods=1
```

<!-- gate: output -->
```text
resourcequota/only-one-pod created
```

Now release v4, which is good in Git:

```bash
release v4 8080 'release v4: good everywhere in Git'
```

<!-- gate: output -->
```text
cff16e1 release v4: good everywhere in Git

t=  0s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v2 b=v2
t=  3s hub=Synced/Healthy b=Synced/Progressing set: web-b=Progressing web-hub=Healthy  live: hub=v4 b=v4
t= 36s hub=Synced/Healthy b=Synced/Degraded set: web-b=Progressing web-hub=Healthy  live: hub=v4 b=v4
```

The canary finished on v4 and is Healthy. Cluster b's rollout needs a second
Pod while it replaces the first: the Deployment's `maxSurge` defaults to 25%,
which rounds up to one Pod ([Deployments][k8sdeploy]). The quota allows one
Pod in all, so the new Pod is refused and the rollout stops. The script waited
for b to be Degraded, 36 seconds after the commit. Here is the state of the
two Applications:

```bash
apps
```

<!-- gate: output -->
```text
NAME      WAVE     SYNC     HEALTH
web-b     rest     Synced   Degraded
web-hub   canary   Synced   Healthy
```

The reason is in the ReplicaSet condition on cluster b. This command
prints it:

```bash
kubectl --context kind-p07-07-b -n p07-07-app get rs -o jsonpath='{range .items[*]}{.status.conditions[*].message}{"\n"}{end}' | grep -m1 -o 'exceeded quota[^"]*'
```

<!-- gate: output -->
```text
exceeded quota: only-one-pod, requested: pods=1, used: pods=1, limited: pods=1
```

The [quota page][quota] says that a request which breaks a quota is rejected
with 403 Forbidden, and the message names the constraint. The lab found the
message on the ReplicaSet, where the rollout reports it.

The hub stays on v4, and the wave does not go back. Check the live
release:

```bash
echo "live release: hub=$(rel hub) b=$(rel b)"
```

<!-- gate: output -->
```text
live release: hub=v4 b=v4
```

<!-- gate: output -->
```text
check: PASS wave 1 finished v4 and stays on it while wave 2 is Degraded
```

Wave 1 finished on v4 and stayed there while wave 2 was Degraded. Nothing in
the run rolled the canary back to match b. Cluster b stays Degraded until
someone removes the cause there. Here is that fix, the manual path. The commit
is unchanged:

```bash
kubectl --context kind-p07-07-b -n p07-07-app delete quota only-one-pod
```

<!-- gate: output -->
```text
resourcequota "only-one-pod" deleted from p07-07-app namespace

t=  0s hub=Synced/Healthy b=Synced/Degraded set: web-b=Progressing web-hub=Healthy  live: hub=v4 b=v4
t= 10s hub=Synced/Healthy b=Synced/Healthy set: web-b=Healthy web-hub=Healthy  live: hub=v4 b=v4
```

<!-- gate: output -->
```text
check: PASS cluster b finished v4 once its cause was removed
```

Once the quota is gone, cluster b's rollout finishes on v4 without any new
commit. The lesson of step 24 is that a change to a cluster outside Git can
hold a wave, and that the strategy waits on it and does not fix it. Look at
each cluster for hand-made quotas, LimitRanges and other policy before you
rely on a wave order.

### Part B, steps 25 and 26: the footprint and the cleanup

Step 25 measures what the two clusters cost to run. The `docker stats`
line reads the memory and CPU of the two kind node containers:

```bash
names=$(docker ps --format '{{.Names}}' | grep '^p07-07-' | tr '\n' ' ')
[ -n "$names" ] && docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $names
```

<!-- gate: output -->
```text
NAME                       MEM USAGE / LIMIT     CPU %
p07-07-b-control-plane     611.3MiB / 15.33GiB   5.77%
p07-07-hub-control-plane   1.18GiB / 15.33GiB    8.04%
```

The hub uses 1.18 GiB and cluster b uses 611.3 MiB. The hub holds more
because it also runs the Git server and Argo CD. The figures are one sample
from this run, and they are not a per-cluster budget.

Memory pressure was zero during the run. The kernel's pressure file
reports averages over 10, 60 and 300 seconds, and every one of them is
0.00 for both the `some` and the `full` line:

```bash
cat /proc/pressure/memory
```

<!-- gate: output -->
```text
some avg10=0.00 avg60=0.00 avg300=0.00 total=26809
full avg10=0.00 avg60=0.00 avg300=0.00 total=22982
```

Step 26 deletes both clusters and checks that no containers are left:

```bash
kind delete cluster --name p07-07-hub
```

<!-- gate: output -->
```text
Deleting cluster "p07-07-hub" ...
Deleted nodes: ["p07-07-hub-control-plane"]
```

```bash
kind delete cluster --name p07-07-b
```

<!-- gate: output -->
```text
Deleting cluster "p07-07-b" ...
Deleted nodes: ["p07-07-b-control-plane"]
```

```bash
docker ps -a --format '{{.Names}}' | grep -c '^p07-07-'
```

<!-- gate: output -->
```text
0
```

The count is 0, so no `p07-07-` container is left. The script's last line is
its summary:

<!-- gate: output -->
```text
lab 07-07: 0 check(s) failed
```

## Waves and cluster upgrades

The same order suits a Kubernetes minor version. Upgrade a canary cluster
first, let it soak, then upgrade the rest, and use the abort rule of step 22:
if the canary does not reach Healthy, the other clusters stay where they are.
A failed canary is a reason to stop and not a reason to push on.

The ApplicationSet strategy governs what runs in the clusters. It orders the
Argo CD syncs of the Applications that each cluster receives. It does not
upgrade a control plane or a node, so the Kubernetes minor upgrade itself is a
cluster-side job. The kubeadm minor upgrade, with the skew rules, is in
[19.07][c1907].
Clusters as objects, where a fleet's clusters are themselves declared, are
chapter [19.08][c1908]. The lifecycle of a cluster and the
version-skew order are in
[08.01](../08-day-2-operations/01-cluster-lifecycle.md).

The Flux version of this pattern is chapter [07.06](06-flux-in-practice.md).
The manifests in this chapter are Argo CD's, and the chapter makes no claim
about Flux.

Three interactions matter once a real upgrade is in the picture. None was
run. First, roll the Kubernetes minor on the canary cluster, then sync the
workload wave onto it: APIs the new minor removed show up there before they
reach the rest of the fleet ([19.07][c1907] has the upgrade itself). Second,
keep syncs off a cluster that is mid-upgrade. The progressive syncs page says a
RollingSync respects sync windows ([page][progsync]), so a window on the
member's Applications can hold a wave while its nodes drain. Third, check the
hub's Argo CD version against the member's Kubernetes minor before you upgrade
the member: Argo CD publishes the Kubernetes versions each release is tested
against ([tested versions][argok8s]).

No cluster upgrade was run in this lab. The releases of steps 21 to 24 changed
the web app and not the Kubernetes version of either cluster. The order and the
abort rule above are carried over from the progressive sync run, and they were
not tested on a Kubernetes upgrade.

## How it works under the hood

The ApplicationSet controller does two jobs in this chapter. The first turns
generator output into Applications. The second decides the order in which
those Applications move, when RollingSync is on.

### The pull request generator

The generator polls the forge API every `requeueAfterSeconds`, and the default
is 30 minutes. The [generator page][prgen] lists webhooks for GitHub and GitLab
only, so with Gitea the poll is the only trigger, and a new pull request can
wait up to one interval before its Application exists.

Each open pull request that passes the filters yields one parameter set. The
set carries `number`, `title`, `branch`, `branch_slug`, `target_branch`,
`head_sha`, `head_short_sha` and the other parameters the generator page
lists. The page also documents `branchMatch`, `targetBranchMatch` and
`titleMatch` filters, which the lab did not use. The template renders one
Application per set.

When a pull request closes, its set is gone from the next poll, and the
controller deletes the Application. The template sets the
`resources-finalizer.argocd.argoproj.io` finalizer on each Application, so the
deletion cascades into the Application's resources. The preview namespace goes
with it, and the Application stays until its resources are gone ([Application
deletion][appdel]).

### RollingSync

RollingSync is a strategy on the ApplicationSet. It is Beta since v3.3.0, and
the Argo CD page says it is "generally considered stable, but there may be
unhandled edge cases". It is off until you turn it on, by the
`--enable-progressive-syncs` flag on the controller, by the
`ARGOCD_APPLICATIONSET_CONTROLLER_ENABLE_PROGRESSIVE_SYNCS` variable, or by
`applicationsetcontroller.enable.progressive.syncs` in `argocd-cmd-params-cm`.
Step 18 shows what an unread strategy looks like: the set is accepted, and
nothing is ordered.

The controller selects Applications into steps by their labels. It starts a
sync by setting the Application's `operation` field, the way the UI and CLI
do, so sync windows and the Application's retry settings apply to it
([progressive syncs page][progsync]). It moves to the next step only when every
Application of the current step is Healthy. The page says the feature "only
interacts with the health of managed Applications", so a test result or a soak
period is not part of that decision.

`maxUpdate` caps how many Applications of a step sync at once. It takes an
integer or a percentage string, and it defaults to 100%. The lab ran one
Application in each step, so it did not exercise the cap.

The ApplicationSet reports each Application in `status.applicationStatus`. The
lab's `waves` helper read it and printed `Waiting` and `Progressing` and
`Healthy`. The status type also defines `Pending`, for a sync that has been
triggered while the Application reports no status yet ([the type in the
source][statuses]).

RollingSync forces autosync off on the Applications it generates, and the
controller logs a warning for each one whose spec still enables it. An
Application that no step matches is left out of the rollout, and you sync it
by hand.

The page documents no rollback. A step that finished stays where it is: in
step 24 the hub kept v4 while b was Degraded, and in step 22 the canary kept v3
until a commit replaced it. The way back is a commit.

## Production notes

> **In production: keep the canary cluster separate from the hub.** The hub
> runs Argo CD and the ApplicationSet. If the canary is the hub, a change that
> breaks the controller also breaks the proof that the change is safe. The lab
> made the hub the canary only to keep the lab to two clusters. Give the
> canary a cluster of its own, and let the hub roll in a later wave.

> **In production: soak the canary, and check more than Deployment
> readiness.** Argo CD marks a Deployment Degraded when its rollout misses the
> progress deadline. A Deployment that is Healthy says little about whether the
> service works. The progressive syncs page recommends resource hooks, such as
> a smoke test after a change, for anything beyond health. [Chapter
> 07.05](05-progressive-delivery.md) shows analysis inside one cluster. Keep
> the soak long enough that the check can fail before the next wave starts.
> The lab did not run a soak.

> **In production: use webhooks where the forge supports them.** Polling
> works everywhere, but it makes a new pull request wait up to one interval.
> The generator page documents webhooks for GitHub and GitLab, which remove
> most of that wait. It lists none for Gitea, so keep the poll there and set
> `requeueAfterSeconds` to a value your team can live with.

> **In production: previews carry seeded data, never production data.** A
> preview is built from a pull request, so nobody has reviewed its contents the
> way they review production. Seed the data, and do not copy it from
> production. DNS, TLS and secrets for previews are not run in this chapter.
> Each needs its own design, and a preview should not get them by default.

> **In production: give previews to trusted authors only.** A preview runs
> whatever image and manifests its pull request carries, so a pull request from
> a fork or an outside contributor should not get one. The pull request
> generator documents a `labels` filter for GitHub and GitLab and none for
> Gitea ([generator page][prgen]), so limit who can open a pull request
> against the repository, narrow it with `branchMatch`, or put a platform check
> in front. Image provenance is in [05.03](../05-security/03-supply-chain.md) and [07.03](03-cicd-pipeline.md).
> The lab did not run any of these.

> **In production: decide how many previews you will pay for.** Each open
> pull request gets a preview, so the number of open pull requests sets the
> number of previews. The quota caps one preview and does not cap the count.
> Ten previews at the ceiling reserve 2.5 GiB of requests, as step 9 works
> out. The generator's `branchMatch`, `targetBranchMatch` and `titleMatch`
> filters narrow which pull requests get a preview ([generator page][prgen]).
> The lab ran none of them.

> **In production: RollingSync is beta, so read the page before you upgrade.**
> The latest Argo CD release on 2026-12-18 is v3.6.7, published 2026-12-15.
> This guide pins v3.5.6, published 2026-10-20, as [chapter
> 07.04](04-gitops-argocd.md) does. Read the progressive syncs page for the
> version you run, and read the release notes before you move to a newer one.
> Do not assume the behaviour you saw on v3.5.6 holds on v3.6.7.

> **In production: set the policy mode before a generator error can delete
> your Applications.** The pull request generator deletes an Application when
> its pull request leaves the list, which is the point of step 10, so a
> generator that returns an empty list removes the previews it owned. The
> `applicationsSync` policy (`create-only`, `create-update`, `create-delete` or
> `sync`) decides which of create, update and delete the controller may do, and
> `preserveResourcesOnDeletion` keeps the resources of a deleted Application.
> For previews, cleanup is the aim, and preserving resources would leave
> namespaces behind. For a fleet, it may suit you. Neither was run. The [page on
> resource modification][crm] has the details.

## Cited, not run

The items below are part of the design, and this chapter did not run them.
Each is tied to the page that describes it. Read the page before you rely on
the item.

- **`deletionOrder: Reverse` and a percentage `maxUpdate`.** `Reverse` deletes
  Applications in the reverse order of the RollingSync steps, needs RollingSync
  with steps, and keeps the ApplicationSet finalizer until every Application is
  gone. A percentage `maxUpdate` caps a step at a share of its Applications.
  Source: the [progressive syncs page][progsync].
- **A webhook in place of polling.** The pull request generator page documents
  webhooks for GitHub and GitLab only. Source: the [generator page][prgen].
- **`applicationsSync` policies and `preserveResourcesOnDeletion`.** The modes
  are `sync`, `create-only`, `create-update` and `create-delete`. Source: the
  [page on controlling resource modification][crm].
- **Sync windows holding a wave.** The progressive syncs page says a
  RollingSync respects sync windows as if a user had pressed Sync. Source: the
  [progressive syncs page][progsync].
- **Pinning `targetRevision` and syncing one Application by hand, as other
  ways back.** The lab ran only the revert commit. An Application of a set is
  generated, and the [page on controlling resource
  modification][crm] says the controller overwrites changes unless
  `ignoreApplicationDifferences` names them, so a pin means a change to the set
  or to that rule. An Application that no step matches is synced by hand, per
  the progressive syncs page.
- **A vCluster per pull request.** [08.04][t0804] names vCluster. It is not run
  here.
- **A Kubernetes minor upgrade of a fleet, in waves.** This lab runs no
  cluster upgrade. [19.07][c1907]
  upgrades one kubeadm cluster by hand, and [19.08][c1908] upgrades one Cluster
  API workload cluster with one edit. Neither is a fleet in waves.
- **Per-preview DNS, TLS, seeded data and secrets, and a price per day.** None
  is run. No price is given because none was measured.
- **The Flux comparison.** It belongs to [07.06](06-flux-in-practice.md), and
  this chapter claims nothing about Flux.

## Quick Reference

The fragments below are secure forms. A fragment with no `kind:` shows the
field you set and no more, and the complete manifests are in the chapter body.

The allow-list entry and strict mode, in `argocd-cmd-params-cm`. The value
is the exact `api` URL of the generator, protocol included. The lab's value
is `http://gitea-http.p07-07-gitea.svc.cluster.local:3000/`. With no value,
every `api` URL is allowed:

```yaml
data:
  applicationsetcontroller.allowed.scm.providers: "https://git.example.com"
  applicationsetcontroller.enable.tokenref.strict.mode: "true"
```

The Gitea block of a pull request generator. The token is read-only and sits in
a Secret in the Argo CD namespace. With strict mode on, that Secret needs the
label `argocd.argoproj.io/secret-type: scm-creds`:

```yaml
generators:
  - pullRequest:
      gitea:
        owner: platform
        repo: shop
        api: https://git.example.com
        tokenRef:
          secretName: gitea-read-token
          key: token
      requeueAfterSeconds: 1800   # the default, 30 minutes
```

The finalizer on the template, so deleting an Application deletes its
resources:

```yaml
template:
  metadata:
    finalizers:
      - resources-finalizer.argocd.argoproj.io
```

The RollingSync strategy, one step for each wave. The template must copy the
wave into the Application's labels, as `wave: '{{index .metadata.labels
"fleet.guide/wave"}}'` does in the lab:

```yaml
spec:
  strategy:
    type: RollingSync
    rollingSync:
      steps:
        - matchExpressions:
            - key: wave
              operator: In
              values: [canary]
        - matchExpressions:
            - key: wave
              operator: In
              values: [rest]
```

The cluster Secret. `namespaces` is the only place Argo CD works in, and
`clusterResources` stays `"false"`. The token and the CA are placeholders:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: cluster-b
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    fleet.guide/wave: rest
stringData:
  name: b
  server: https://cluster-b.example.com:6443
  namespaces: shop
  clusterResources: "false"
  config: '{"bearerToken":"<token of a ServiceAccount in shop>","tlsClientConfig":{"caData":"<base64 CA of cluster b>"}}'
```

Read the set's status for each Application:

```bash
kubectl get applicationset fleet -n argocd -o jsonpath='{range .status.applicationStatus[*]}{.application}{"\t"}{.status}{"\n"}{end}'
```

Ask Argo CD to re-read every Application from Git. This refreshes the cache
and syncs nothing:

```bash
kubectl annotate applications --all argocd.argoproj.io/refresh=hard -n argocd
```

Checklist before you turn a preview or a rollout on:

- The allow-list holds the exact `api` URL of the forge, and no other. An
  empty list allows every `api` URL.
- `applicationsetcontroller.enable.tokenref.strict.mode` is `"true"`, and the
  token Secret carries the label `argocd.argoproj.io/secret-type: scm-creds`.
- The Argo CD token can read, and the reaper holds its own token.
- Progressive syncs is on. The lab restarted the ApplicationSet controller
  after it changed the key, and did not test whether that is needed.
- The preview's platform objects and the pull request's workload are fenced
  apart, or you have review on both paths (step 8).
- The template copies the wave into the Application labels.
- Every preview namespace carries a ResourceQuota, and you have decided how
  many previews you will pay for.
- `preserveResourcesOnDeletion` and the policy mode are set on purpose.
- The canary cluster is not the hub, and the soak has a check of its own.
- No hand-made quota, LimitRange or policy sits in one cluster and not in Git.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the
> exercise; the answer is the check.

1. **A pull request edits `platform/preview-base/quota.yaml` on its own branch
   to allow ten Pods. What happens to its preview, and what did the lab
   show?**
    <details><summary>Show answer</summary>

    Nothing changes for the preview. The first source of the ApplicationSet is
    the platform path at `main`, so the pull request's edit never reaches the
    preview namespace, and a Pod past the `main` ceiling is refused with 403
    Forbidden, as step 8 shows. The quota changes only by a merge to `main`,
    which the platform owners review. The lab did not try this edit, so the
    answer rests on how the sources are written. It also did not try a pull
    request that adds a quota object, a NetworkPolicy or a Namespace under
    `deploy/`, which the project's whitelist would not tell apart from the
    platform path.

    </details>

2. **Why does the reaper close pull requests and not delete the stale
   namespaces itself?**
    <details><summary>Show answer</summary>

    Closing the pull request is the input the generator reads. Once the
    parameter set is gone, the ApplicationSet deletes the Application, and the
    finalizer removes its resources, the namespace included. A namespace
    deleted directly would leave the pull request open and the generator would
    render the Application again, so the preview would come back (this follows
    from the design, and the lab did not delete a namespace by hand). One
    deletion path keeps Git as the record. The reaper also holds a Gitea token
    with `write:repository` and `write:issue`, and no Kubernetes role at all, so
    a leaked token cannot touch the cluster.

    </details>

3. **web-b is Waiting and the hub is Degraded. What is held, what is not
   undone, and what put it right in the lab?**
    <details><summary>Show answer</summary>

    Held: wave 2. RollingSync waits for every Application of the earlier step to
    be Healthy, so cluster b stays OutOfSync on the old release. Not undone: the
    hub keeps the release that degraded, and the page documents no rollback. In
    the lab a commit that put v2 back into Git was the way back, and the hub
    went Healthy again. Cluster b was running v2 all along, so it needed no
    sync.

    </details>

4. **You set the strategy on an ApplicationSet. It is accepted, but nothing
   syncs and `status.applicationStatus` is empty. Name two causes.**
    <details><summary>Show answer</summary>

    First, progressive syncs is off on the controller, as in step 18. The
    strategy is in the spec, and nothing reads it. Turn it on with the flag, the
    variable or the `argocd-cmd-params-cm` key. Second, the template does not
    copy the wave into the Application labels, so no step matches any
    Application. An Application that no step matches is left out of the
    rollout, and you sync it by hand. The second cause was not run.

    </details>

5. **Cluster b shows Unknown with the message `configmaps is forbidden`.
   What is wrong, and how do you fix it without widening the Role to more than
   the fleet needs?**
    <details><summary>Show answer</summary>

    Argo CD lists every kind it can discover in a namespaced cluster, and the
    token's Role does not cover ConfigMaps. Set `resource.inclusions` to the
    kinds the Role grants, which are ServiceAccount, Pod, Deployment and
    ReplicaSet, as the lab does. The other way is to add the kind to the Role,
    in that one namespace. Either way the Role and the inclusions name the same
    kinds, and `namespaces` and `clusterResources: "false"` on the cluster
    Secret keep the token in one namespace.

    </details>

6. **The generator points at a Git server that is not on the allow-list. What
   happens, and what is the exception?**
    <details><summary>Show answer</summary>

    The controller rejects the generator. The ApplicationSet gets an
    `ErrorOccurred` condition that says `scm provider not allowed` and names the
    allowed address, and no Application is made, as step 12 shows. The
    exception is an entry in `applicationsetcontroller.allowed.scm.providers`,
    the exact `api` URL with its protocol, added by an admin after review. Do not
    switch the check off to get past the rejection.

    </details>

7. **In what order does a minor upgrade run across a fleet, and which chapter
   runs the cluster side?**
    <details><summary>Show answer</summary>

    The canary cluster goes first, separate from the hub. It soaks, with a
    check that goes beyond Deployment readiness, and the other clusters wait
    until it is Healthy. The ApplicationSet orders the Argo CD syncs and does
    not upgrade a control plane or a node. The cluster side is
    [19.07][c1907].
    This chapter ran the wave order on a change to a Deployment, and it ran no
    Kubernetes upgrade.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.11: Building Platform
  Services.** Platform services built for application teams, which is the
  frame for previews and for upgrading a fleet in waves.
- Argo CD, [progressive syncs][progsync], the [pull request generator][prgen],
  the [allow-list of SCM providers][scmallow], [controlling resource
  modification][crm] and [application deletion][appdel].
- Argo CD, [declarative setup][decl], for the cluster Secret.
- Kubernetes, [Deployments][k8sdeploy], [resource quotas][quota] and [limit
  ranges][limitrange].
- The [Gitea Helm chart index][giteachart].
- The [git-daemon manual][gitdaemon].

[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50454031362
[prgen]: https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators-Pull-Request/
[scmallow]: https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Appset-Any-Namespace/
[progsync]: https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Progressive-Syncs/
[crm]: https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Controlling-Resource-Modification/
[appdel]: https://argo-cd.readthedocs.io/en/stable/user-guide/app_deletion/
[decl]: https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/
[statuses]: https://github.com/argoproj/argo-cd/blob/v3.5.6/pkg/apis/application/v1alpha1/applicationset_types.go#L888
[healthsrc]: https://github.com/argoproj/argo-cd/blob/v3.5.6/gitops-engine/pkg/health/health_deployment.go#L39-L43
[scmsrc]: https://github.com/argoproj/argo-cd/blob/v3.5.6/applicationset/generators/scm_provider.go#L125-L130
[tokenrefsrc]: https://github.com/argoproj/argo-cd/blob/v3.5.6/applicationset/utils/kubernetes.go#L35-L37
[k8sdeploy]: https://kubernetes.io/docs/concepts/workloads/controllers/deployment/
[rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[argok8s]: https://argo-cd.readthedocs.io/en/stable/operator-manual/tested-kubernetes-versions/
[quota]: https://kubernetes.io/docs/concepts/policy/resource-quotas/
[limitrange]: https://kubernetes.io/docs/concepts/policy/limit-range/
[giteachart]: https://dl.gitea.com/charts/index.yaml
[giteaapi]: https://gitea.com/swagger.v1.json
[gitdaemon]: https://git-scm.com/docs/git-daemon
[c1106]: ../11-advanced-production-patterns/06-multi-cluster-and-fleet.md
[t0804]: ../08-day-2-operations/04-multi-tenancy-and-namespaces.md
[c1907]: ../19-running-kubernetes-yourself/07-upgrades-certificates-and-version-skew.md
[c1908]: ../19-running-kubernetes-yourself/08-cluster-api-and-clusterclass.md
[c1505]: ../15-day-to-day-production-ops/05-production-secrets-vault-eso.md
