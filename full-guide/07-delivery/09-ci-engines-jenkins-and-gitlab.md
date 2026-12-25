# 09: CI engines on Kubernetes: Jenkins and GitLab CI

> A CI engine on Kubernetes is a controller that keeps state, plus agents
> that run each job in a Pod. The controller and the agent namespace need the
> same care as any other workload, because a Jenkinsfile or a
> `.gitlab-ci.yml` can ask for things that the cluster should refuse.

**Estimated time:** about 95 min read (an estimate from the length) · about 10
min hands-on for Parts A and B (the recorded run took 506 s) · Part C is
runner evidence only (502 s on a 4 vCPU runner with about 16 GiB)

**Tier:** A, kind on your machine for Parts A and B. Part C needs more memory
than a small host has, so it is runner evidence only. Run the lab only
against clusters you own.

**Prerequisites:** [07.03](03-cicd-pipeline.md): the pipeline this chapter
translates · [05.01](../05-security/01-authn-authz-rbac.md): ServiceAccounts
and RBAC · [05.02](../05-security/02-pod-security.md): the Pod Security levels
· [02.06](../02-networking/06-network-policies.md): NetworkPolicy

**You'll know after this:**

- name the state that Jenkins, GitLab CI and the other engines keep, and where
  it lives
- explain why each build runs in a Pod, and why the node's container socket is
  not the answer
- set the Pod Security level and the ServiceAccount of an agent namespace
- say which credentials a job can reach, and which ones it should never see
- name the threats that a Jenkinsfile or a GitLab pipeline can carry into the
  cluster, and the control for each

<!-- tags: ci, jenkins, gitlab, kubernetes-executor, jcasc, rootless-buildkit, pod-security, platform -->

## Why this exists

GitHub Actions has its own chapters.
[07.03](03-cicd-pipeline.md) builds the pipeline, and
[15.02](../15-day-to-day-production-ops/02-application-cicd-pipelines.md) runs
application pipelines on it. Its runners on Kubernetes are covered in
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md).
This chapter owns the two other engines that most teams meet, Jenkins and
GitLab CI, and how each one uses Kubernetes to run its agents. It also says
where Azure Pipelines and two Kubernetes-native engines, Tekton and Argo
Workflows, differ, so that the choice of engine is made on facts.

The change is the same for both engines. A build no longer runs on a
long-lived machine with a shared container daemon. It runs in a Pod that is
created for the job and deleted after it. That moves the build under the
cluster's rules. Pod Security, ServiceAccounts, RBAC and NetworkPolicy now
decide what a build can reach.

A build that mounts the node's container socket skips those rules. Anything
that talks to the socket starts containers directly on the node, where no Pod
Security level, admission policy or NetworkPolicy applies to them. So this
chapter never mounts the socket, and it does not offer it as a shortcut for a
slow build. [Part 05 ch.02](../05-security/02-pod-security.md) covers the
Pod-level rules that the agents must pass instead.

Pipelines that build infrastructure rather than applications are a separate
job.
[14.07](../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md)
covers those pipelines, and
[14.01](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md)
covers the state they write.

The builder that these pipelines call is the subject of
[07.08](08-image-builds-and-registry-operations.md), which this chapter uses and does not teach.

## Mental model

### The five parts every engine shares

Every CI engine has the same five parts, whatever it is called:

1. **A controller with state.** It takes a job from a queue, keeps the record
   of each run, and decides which agent runs each step. Jenkins keeps its
   state in `$JENKINS_HOME`, on the controller's volume. GitHub holds the
   queue and the logs for GitHub Actions. Tekton and Argo Workflows keep their
   runs as Kubernetes objects in the cluster.
2. **Agents.** The Pod, VM or process that runs a job's steps. The agent is
   where the code runs, so it is where a malicious change does its harm.
3. **A job definition.** The Jenkinsfile, the `.gitlab-ci.yml`, a Tekton Task
   or an Argo template. The definition lives in a repository. Anyone who can
   push to that repository can change what runs, and that is the root of most
   threats in this chapter.
4. **Credentials.** The keys a job needs to pull an image, push one, or reach
   a cloud API. Each engine has its own way of handing them to a job, and the
   way decides how far a stolen key reaches.
5. **Scaling.** Who creates an agent when work arrives, and who deletes it
   when the work is done. An agent that is never deleted keeps whatever it was
   given.

Two things set the boundary on Kubernetes, whichever engine you run. The first
is the Pod Security level of the namespace the agent Pod is created in. The
second is the ServiceAccount that the Pod runs with. The engine's own rules
decide who may ask for an agent Pod. The namespace and the ServiceAccount
decide what that Pod may do once it exists.

The image build is the hard case, and Part A shows it. A rootless BuildKit
container needs an unconfined seccomp profile, which `restricted` refuses, so
the builder gets a namespace of its own at `privileged`, a ServiceAccount with
no rights, and an admission policy that narrows what that namespace may admit.
Step 4 of Part A shows the builder refused by `restricted`, and failing to map
user IDs when escalation is off. The policy holds the whole namespace to the
Pod Security `baseline`, and every ordinary container to restricted-style
rules as well. One container, the pinned builder, is excepted for its two
Unconfined profiles. Step 11 shows the policy refusing a privileged hostPath
Pod, then 103 probes and a second build under it.

The table below compares the six engines on the attributes that matter for
that boundary. It is a comparison of design, not a ranking. Each cell is
short, and the paragraphs after the table explain the cells that need more
than a few words.

| Attribute | GitHub Actions | GitLab CI | Jenkins | Azure Pipelines | Tekton | Argo Workflows |
|---|---|---|---|---|---|---|
| Where state lives | GitHub holds the queue, dispatch, status and logs | The GitLab server, with its own state | `$JENKINS_HOME` on the controller's volume | The Azure DevOps service | Kubernetes objects: each run is a resource | The Workflow object itself, a live object in the cluster |
| How agents scale | Runner scale set through ARC; one ephemeral runner Pod per job | Kubernetes executor; one job Pod per job | Kubernetes plugin; one agent Pod per agent, deleted after the build | Microsoft-hosted VM per job, or self-hosted agents; KEDA can scale a pool (agents page, 2026-11-18) | One Pod per Task run | Templates usually run a container; Argo schedules it as a Pod |
| How secrets reach a job | Secrets are held in GitHub; a job asks for `id-token: write` to get an OIDC token ([07.03](03-cicd-pipeline.md)); runner Pods are in [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md) | CI/CD variables (masked, protected) are the usual route; `id_tokens` gives a job OIDC tokens for third-party services ([variables page](https://docs.gitlab.com/ci/variables/)) | Jenkins credentials in `$JENKINS_HOME`, or a Kubernetes Secret mounted into the agent Pod (the lab's choice) | Variable groups and service connections; workload identity federation avoids stored secrets (connect-to-azure page, 2026-12-03) | A Secret as an env `secretKeyRef` or a secret volume in a Task step ([Tasks page](https://tekton.dev/docs/pipelines/tasks/)) | A `secretKeyRef` env entry or a secret volume on the template's container ([Argo secrets page](https://argo-workflows.readthedocs.io/en/latest/walk-through/secrets/)) |
| Tenancy | Runner tenancy is the subject of [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md) | One namespace for all job Pods, or one per job with `namespace_per_job` | One controller serves every job; agents run in one agent namespace | Microsoft-hosted jobs get a fresh VM; a self-hosted pool is a set of machines you run (agents page, 2026-11-18) | Runs live in the namespace that holds them | Workflows live in the namespace that holds them |
| What a compromised job can reach | Its runner Pod, until the Pod is deleted after one job, and the secrets the job was given | Its job Pod, its ServiceAccount and its namespace, every CI/CD variable and `CI_JOB_TOKEN` or `id_tokens` token injected into the job, and whatever egress allows | Its agent Pod and that Pod's ServiceAccount, in the agent namespace, every Secret mounted into the Pod (the lab's `registry-push`), and whatever egress allows | A fresh VM that is discarded, or a self-hosted agent's machine (agents page, 2026-11-18) | The Task's Pod and its ServiceAccount, the Secrets it mounts, and whatever egress allows | The template's Pod and its ServiceAccount, the Secrets it mounts, and whatever egress allows |

The first row says where the record of a run lives, and that decides what a
controller compromise costs. Jenkins is the case to watch. The controller
holds `$JENKINS_HOME`, and the Jenkins documentation says to back up
`secrets/master.key` and `secrets/hudson.util.Secret` separately from the
rest, because those two files decrypt the stored credentials. The lab's backup
of `config.xml`, `jobs` and `secrets` from the controller's home was 47 KB,
and it held both key files.

The scaling row shows the lifetime of an agent. GitHub's runner Pods are
ephemeral: each one takes a just-in-time token, runs one job and is deleted.
Jenkins and GitLab follow the same pattern, one Pod for each unit of work,
created for it and deleted after it. Azure's self-hosted container can be run
with `--once` so that Kubernetes restarts it after each job. KEDA's
`azure-pipelines` scaler can scale a pool of agents from the queue.

The secrets row is where a stolen key starts. Azure's Microsoft guidance says
that workload identity federation for a service connection "eliminates the
need for secrets". The approvals and checks on an environment are not defined
in the YAML file. Resource owners manage them in the web interface, so a
pipeline author cannot change them from the repository.

The tenancy row is where a shared engine can leak between teams. A Jenkins
controller that serves every team is the single point that all teams share. A
GitLab runner that puts every job in one namespace shares that namespace with
every job, unless `namespace_per_job` is set. That setting has a cost:
`namespace_per_job` needs a ClusterRole and ClusterRoleBinding so the runner can
create, delete and list namespaces, so it trades a namespaced Role for
cluster-wide rights. It is cited, not run ([executor page][gl-exec]).

The last row is the one to check first in any review. It asks what a
compromised job can reach. The answer is the job's Pod and ServiceAccount, the
namespace around them, every credential injected into the job (a mounted
Secret, a GitLab CI/CD variable or `CI_JOB_TOKEN`, an `id_tokens` token), and
whatever egress allows. Make sure the ServiceAccount can do nothing that the
job itself does not need.

The lab checked the Jenkins and GitLab answers on a kind cluster. The sections
below show the Jenkins and GitLab details that the table only names.

### Azure Pipelines, cited and dated

Azure Pipelines is the one engine in the table that this chapter did not run.
Its column is cited from Microsoft's pages, read on 2026-12-21, with the dates
the pages carry:

- The [agents page][az-agents], updated 2026-11-18, says that a
  Microsoft-hosted agent is a fresh virtual machine for each job, and that it
  is discarded afterwards.
- The [Docker agent page][az-docker], updated 2026-09-04, says that
  docker-based tasks do not work in a Pod on Kubernetes 1.19 and later,
  because there is no Docker-in-Docker.
- The [connect-to-Azure page][az-conn], updated 2026-12-03, says that the
  Azure DevOps issuer `https://vstoken.dev.azure.com` retires on 2027-07-01 in
  favour of the Microsoft Entra issuer for public-cloud connections that use
  workload identity federation. It also says that unused Azure Resource
  Manager connections may be disabled after 100 days.

KEDA has an [azure-pipelines scaler][keda] for agent pools. Read its page for
the settings, and check the Microsoft pages above before you plan a pool. The
translation of this chapter's pipeline into Azure's YAML is in Part B, with
the same caveat: it is cited, not run.

## Threats and controls

These threats are specific to CI engines on Kubernetes. Each one names the
control this chapter teaches and the chapter that goes deeper.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| A Jenkinsfile author asks for a privileged Pod | Pod Security level `restricted` on the agent namespace, plus a ValidatingAdmissionPolicy that holds the namespace to baseline except the pinned builder | [05.02](../05-security/02-pod-security.md), [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A build reads credentials it does not need | Agent ServiceAccount with no rights; the push Secret sits in a namespace that only trusted Jenkinsfile authors can create Pods in, or is replaced by OIDC | [05.01](../05-security/01-authn-authz-rbac.md), [18.10](../18-devsecops-practice/10-secrets-practice-and-leak-response.md) |
| Another namespace reaches the registry or the controller | Default-deny ingress, an allow from the builds namespace only to the registry (port 5000) and the controller (ports 8080, 50000), and a credential at the registry | [02.06](../02-networking/06-network-policies.md) |
| The controller itself becomes the target | Builds run on agents only, the controller's ServiceAccount cannot read Secrets, and the pipeline is treated as attack surface | [18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md), [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md) |
| Plugins change under the controller | Pinned plugin versions in the chart values, reviewed when they change | [18.05](../18-devsecops-practice/05-dependency-attacks-and-update-automation.md) |
| A long-lived push credential is stored in the engine | Short-lived OIDC tokens for a cloud or a registry, not a stored key | [10.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md) |
| The runner manager holds cluster-wide rights | The runner's Role lives in the job namespace, and its ServiceAccount may create Pods there and nowhere else | [18.09](../18-devsecops-practice/09-runners-and-repository-governance.md) |

Each row is covered in the paragraphs below, with the lab's result where the
lab tested it.

### A Jenkinsfile asks for a privileged Pod

A Jenkinsfile is code. The author can write a `podTemplate` that asks for a
privileged container, a host mount or a host network. The engine's own rules
do not stop the request. The cluster does.

The control has two parts. The agent namespace carries the `restricted` Pod
Security label, so the default refusal applies to every agent Pod in it. Where
a build needs a looser level, such as the image builder described above, its
namespace is labelled `privileged` for that builder alone, and a
ValidatingAdmissionPolicy is bound to that namespace. In the lab, the
controller's ServiceAccount could create a privileged hostPath Pod in the
`privileged` agent namespace, which a server dry run confirmed. With the
policy applied, the same dry run was refused, and the builder's own shape was
still admitted, as was a real second build. A battery of 103 probes matched
what the policy was written to do. Pod Security alone was not enough for that
namespace. The policy is the inner control, and who may create Pods in the
namespace is the outer one.

### A build reads credentials it does not need

The plugin README is direct on this point. Untrusted actors must be denied
even read-only access to the agent namespace, and an agent Pod must not run
with a ServiceAccount that has permissions in its own namespace. The agent
ServiceAccount in the lab could neither create Pods nor read Secrets. The
controller's ServiceAccount could create agent Pods in the agent namespace,
and could not read its Secrets.

That is not the whole answer for the push credential. The lab's
`registry-push` Secret sits in the agent namespace, so a Pod created there
can mount it with a `secretKeyRef`, and creating a Pod is all that takes. No
right to read Secrets is needed. The credential is scoped to the namespace,
not to a job. Keep one namespace for each level of trust, and treat the right
to edit a Jenkinsfile as the right to use every Secret in that namespace.

Jenkins also masks a secret value in the console log wherever the value
appears. Masking is not a control on its own. In the lab, a user name of three
letters was masked inside an unrelated word, so the word "labs" printed as
"****s". That happened in the third recording, which is not in the committed
transcript. Read masking as hygiene for the log, and keep the secret out of the
agent's reach.

### The registry accepts only the builds namespace

The lab tested the ingress side with a NetworkPolicy. The three namespaces
have default-deny ingress, and one allow rule opens the registry's port 5000
to the builds namespace. A probe Pod in the Jenkins namespace, which has no
allow rule, could not reach the registry: curl reported an HTTP status of 000,
which means no connection. The same probe in the builds namespace reached the
registry, and the registry answered 401 because the request had no credential.
Both results are the point: the network refuses the wrong namespace, and the
registry refuses a request without a credential. Neither one relies on the
caller being honest.

This lab sets no egress policy, so it did not test what a build can reach.
A build Pod can still call the API server and the node and cloud metadata
addresses. [02.06](../02-networking/06-network-policies.md) covers egress.

### The controller becomes the target

A Jenkins controller holds the credentials, the job definitions and the
ability to create agents. An attacker who controls a build and reaches the
controller can use all three. The chart's default is built against that risk.
`controller.numExecutors` is `0`, so no build runs on the controller, and the
Jenkins documentation advises building on agents, not on the built-in node.
The controller's own container meets the `restricted` defaults: a non-root
user with UID 1000, a read-only root filesystem, no privilege escalation, all
capabilities dropped and the `RuntimeDefault` seccomp profile.

Two other pages go deeper.
[18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md) covers
attacks on a pipeline.
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md)
covers runner Pods and the GitHub runner controller.

### Plugins change under the controller

The chart values pin five plugins in `controller.installPlugins`. Its
`installLatestPlugins` setting means that the dependencies of those plugins
are fetched at their latest versions. So the pin covers only the plugins you
list, and a plugin that arrives as a dependency is not pinned by you. Jenkins
does not pin plugins for you either: its "pinned plugins" feature was removed
in 2.0, and a bundled plugin that was updated by hand gets a `.jpi.pinned`
file. Write the versions you want into the chart values, and review the
changes when you bump them.

### A long-lived push credential

A push key that sits in the engine for a year is the credential that an
attacker most wants. GitLab's `id_tokens` keyword gives a job OIDC tokens for
third-party services, so the job needs no stored key to use them. The cloud
side of that exchange is covered in
[10.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md). Azure's
workload identity federation is the same idea for service connections.

### The runner manager holds cluster-wide rights

The GitLab runner manager needs to create job Pods, read their logs and attach
to them. The chart's `rbac.create` defaults to `false`. With it on and
`rbac.rules` empty, the chart's Role grants every verb on every resource of
the core API group in the job namespace, so the lab writes the rules out. The
Role, as GitLab documents it, lives in the job namespace, and Part C step 4
lists its verbs. In the lab, the runner's ServiceAccount could create Pods in
the job namespace only. It could not create cluster role bindings, and it
could not read Secrets in `kube-system`. Keep the runner's rights at that
size, and set `runners.jobNamespace` to a namespace of its own.

## Diagrams

### An agent Pod for one build (Mermaid)

Jenkins' Kubernetes plugin creates one Pod for each agent and deletes it after
the build. In the lab, one build ran that way. The agent Pod was Pending at 8
seconds and Running at 17 seconds. The build reported SUCCESS after 110
seconds. The Pod was gone afterwards.

The diagram shows the lifecycle. The `jnlp` container is the agent. Its name
is a historical one, which the plugin keeps for backward compatibility. It
connects back to the controller, and the stages run as containers in the same
Pod. Containers in one Pod share a network and a ServiceAccount, so a stage
has the same reach as the agent.

```mermaid
sequenceDiagram
    autonumber
    participant C as Jenkins controller
    participant K as Kubernetes API
    participant P as Agent Pod
    C->>K: create Pod in the agent namespace
    K->>P: schedule and start
    P->>C: jnlp container connects back
    C->>P: run the stages
    Note over P: each stage runs in a container of this one Pod
    P->>C: build result
    C->>K: delete the Pod
    K-->>P: Pod removed
```

GitLab's Kubernetes executor makes a similar Pod for each job. It has a
`build` container, a `helper` container and one container for each service.
The helper runs the pre-build and post-build steps. The lab's pipeline ran six
jobs this way on the Kubernetes executor, and the job Pods ran under the
`restricted` level. Their build container had a read-only root, no
capabilities and no escalation, and no ServiceAccount token was mounted.

### Where Jenkins and GitLab keep state (Mermaid)

The diagram shows where each engine keeps state. Ephemeral Pods hold no state
that outlives the job, so what matters is the controller and the store it
writes to.

```mermaid
flowchart LR
    subgraph jenkins[Jenkins controller Pod]
        home[(JENKINS_HOME<br/>jobs, config, secrets)]
    end
    subgraph agentns[Agent namespace]
        agent[Agent Pod<br/>deleted after the build]
    end
    jenkins -->|creates| agentns
    subgraph gitlab[GitLab]
        server[GitLab server<br/>its own state]
        runner[Runner manager]
        jobpod[Job Pod<br/>deleted after the job]
    end
    server --> runner
    runner -->|creates| jobpod
```

Read the diagram in terms of what a backup must cover. The Jenkins volume
holds everything that makes the controller what it is. The two key files under
`secrets/` must be backed up separately from the rest, because they decrypt
the credentials. The GitLab server keeps its own state, and the runner manager
keeps none that a job needs after the job is deleted.

Terraform state for infrastructure that a pipeline applies is a separate
store, and
[14.01](../14-eks-in-production-a-to-z/01-terraform-state-in-production.md)
covers it. A CI engine's state and infrastructure state should not share a
volume or a bucket.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/07-09.sh](../examples/security-lab/labs/07-09.sh) and
[labs/07-09-gitlab.sh](../examples/security-lab/labs/07-09-gitlab.sh) run, so
do not paste them as they stand.

The lab has three parts. Part A runs a Jenkins controller with its build
agents on a kind cluster. The controller is installed from its Helm chart and
configured as code, so no step needs the web interface, and a pipeline builds
and pushes a rootless image. Part B runs the same pipeline translated to
`.gitlab-ci.yml` with gitlab-ci-local. Part C runs GitLab CE with a runner
whose jobs are Pods, and it is runner evidence only.

Output blocks are captured from the lab runs and match the recorded
transcripts line for line. A line `# ...` marks where lines were left out.
Commands are in their own blocks, copied from the transcripts or, where a
script runs a command inside a helper function, from the script.

### Lab header

- **Tier A.** The lab runs on a kind cluster. Parts A and B were recorded on
  a GitHub-hosted runner: Ubuntu 26.04.1, kernel 7.0, 4 vCPU and about 16 GiB,
  with Docker 29.4.2. Part C was recorded in its own run, on a runner VM of
  the same size class: Ubuntu 26.04.1, 4 vCPU and about 16 GiB, with Docker
  29.4.2.
- **Versions.** kind v0.33.0 with the node image for Kubernetes v1.37.0,
  kubectl v1.37.2, Helm v3.22.1. Jenkins chart 5.15.20, Jenkins LTS 2.580.3,
  Kubernetes plugin 4568.v451eb_61b_83ea_, Configuration as Code plugin
  2160.v83dd55ee0c65, job-dsl plugin 3759.v91c1108cc4dd. BuildKit v0.35.2
  rootless for the build. In Part B, gitlab-ci-local 4.79.1. In Part C, GitLab
  CE 19.7.0, GitLab Runner 19.7.0 and the `gitlab/gitlab-runner` chart 0.96.0.
- **Recorded runs.** Parts A and B ran in
  [this GitHub Actions run][r1]
  (`07-09.sh`); its step 11 holds the probes and a second build. Part C ran in
  [this one][r2]
  (`07-09-gitlab.sh`).
- **Script and transcript.** [`labs/07-09.sh`][r3] runs Parts A and B, and
  [`labs/07-09-gitlab.sh`][r5] runs Part C. Both recordings are in one file,
  [`evidence/07-09.txt`][r4]: Parts A and B first, then a divider line, then
  Part C. The header of each recording names this chapter, and the recordings
  are otherwise as the harness wrote them.
- **Cleanup.** The script's exit trap uninstalls the Jenkins release, deletes
  the four admission objects it made (two policies and two bindings), and
  deletes the five namespaces without waiting for them: the three of Part A
  and the two probe namespaces of step 11, `p07-09-other` and `p07-09-old`.
  It then removes its working directory. In Part B,
  gitlab-ci-local starts each job as a container on the machine's Docker
  engine. The Part C script has its own trap: it uninstalls the runner,
  deletes the runner's two namespaces and removes the GitLab container with
  its volumes.
- **A kind node is a container.** Each kind node is a Docker container that
  shares the host's kernel. The memory figures below are for those containers,
  not for virtual machines.
- **Memory, Part A.** After two builds, the controller had 580 MiB of
  anonymous memory and 878 MiB in `memory.current`. Its `memory.peak` was 885
  MiB, which counts page cache. The agent containers' anonymous peaks are
  those of build 1 only: 76 MiB for `jnlp`, 696 MiB for `go` and 472 MiB for
  `buildkit`. The node container's highest sample was 2300 MiB and it stood at
  1.427 GiB at the end. The whole script took 506 seconds.
- **Memory, Part C.** The GitLab CE container held 2.53 GiB when it became
  ready. After the pipeline ran, it used 2396 MiB of anonymous memory, with a
  `memory.peak` of 3912 MiB that includes page cache. This
  part is labelled "runner, not reproducible on a small host". The script
  refuses to start unless at least 7000 MiB is available, and it also stops
  on a host that does not report its available memory in `/proc/meminfo`.
  GitLab's [install requirements][r7] list 8 vCPU and 16 GB as the baseline
  for a single node. The whole Part C script took 502 seconds.
- **What did not work the first time.** Parts A and B were recorded twelve
  times, and Part C eight times, and the last recording of each is the one this
  chapter quotes. The admission policy of step 11 came with the last five
  recordings of Parts A and B; one earlier attempt did not start, because it
  was given no cluster and the script refuses to run without a kind context. The
  list below is from the earlier ones.
  - Two Configuration as Code sources set `disableRememberMe`: the chart's
    default configuration and a configScript. Jenkins refused to boot with
    "Found conflicting configuration", the controller crash-looped and the
    install timed out. Removing the duplicate fixed it.
  - The rootless builder first failed on a read-only `/home/user/.local/tmp`.
    A later recording showed `drop: ALL` removing the SETUID and SETGID
    capabilities that `newuidmap` needs. The Ubuntu AppArmor sysctl that
    blocks the user namespace was found before the first recording, and step 1
    below lifts it.
  - Part C's job Pods were refused by `restricted` until the
    `init-permissions` container had a security context of its own.
  - Jobs whose image set no `HOME` failed on the read-only root filesystem
    until `HOME` was `/tmp`.
  - A `wget | head` pipe died of SIGPIPE, and `wget` exits 1 on a 404.
  - The plugin API query contains square brackets, so `curl` needs `-g` to
    turn off URL globbing.
  - Jenkins masks a secret value wherever it appears in the console. A
    three-letter user name turned the word "labs" into "****s" in the second
    recording. The final user name is `ci-pusher`.
  - A first version of the second build's summary printed `escalation=unset`
    for a value of `false`, because the `//` operator of `jq` treats false as
    missing.
  - The policy's refusal of a namespace was not the first line of `kubectl
    apply` output in one recording, so the lab's check, which read the first
    line, failed.

### Before you start

You need a Linux host with a running Docker engine, kind v0.33.0, kubectl
v1.37.2, Helm v3.22.1, `jq`, `curl`, `git` and `tar`. On Ubuntu 24.04 and
later the lab also needs `kernel.apparmor_restrict_unprivileged_userns=0`.
On a GitHub Actions runner the script sets it. On any other host it stops and
asks you to set it yourself, on a throwaway host, because the setting applies
to the whole machine. The script writes its manifests into its working
directory and runs each command from there, so run it from a directory you can
write to. The script deletes that directory when it exits, so keep any output
you want from the transcript before you run it again.

The lab cluster is the restricted kind cluster from
[chapter 00.07][r8] and its
`cluster-restricted-default.yaml`. Its default CNI enforces NetworkPolicy, and
the cluster-wide default is `restricted`. Part A's namespaces set their own
labels on top of that default.

### Part A: Jenkins on kind, configured as code

Not every object in Part A is shown as a manifest below. The shown manifests
are the namespaces, the network policies, the registry, the chart values and
the Jenkinsfile. The ServiceAccount `p07-09-agent`, the `registry-htpasswd`
and `registry-push` Secrets and the `jenkinsfile` ConfigMap are made by
`kubectl create` commands, which this part prints where the object first
matters. The probe Pods of step 4 and the `nettest` Pod of step 8 are written
by [`labs/07-09.sh`][r3] only. `nettest` and `probe-restricted` run as the
`default` ServiceAccount of their namespace, with its token not mounted. The
other probes run as `p07-09-agent`.

#### Step 1: the host and the cluster

The cluster is up and the tools answer. The kind control-plane node is a
container, which is the only node in this cluster.

```bash
kubectl get nodes
kubectl version -o json | jq -r '"server " + .serverVersion.gitVersion'
helm version --template '{{.Version}}{{"\n"}}'
```

<!-- gate: output -->
```
NAME                      STATUS   ROLES           AGE   VERSION
bookstore-control-plane   Ready    control-plane   38s   v1.37.0
```

<!-- gate: output -->
```
server v1.37.0
```

<!-- gate: output -->
```
v3.22.1
```

The lab's own note says that the runner VM restricts unprivileged user
namespaces on Ubuntu 24.04 and later. A rootless builder cannot create its
user namespace while that restriction is on. The VM is discarded after the
run, so on a GitHub Actions runner the script lifts the restriction itself. On
any other host it prints a message and exits, and you run the command below
yourself. Do this on a throwaway VM only. The setting is host-wide.

```bash
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
```

<!-- gate: output -->
```
kernel.apparmor_restrict_unprivileged_userns = 0
```

#### Steps 2 and 3: namespaces, a registry, the credential Secret

Three namespaces hold the lab. The controller and the registry run at
`restricted`. The build agents run in `p07-09-builds`, which is `privileged`,
because the rootless builder needs an unconfined seccomp profile and
`restricted` refuses one. The `baseline` level stays on for audit and warn, so
the Pod's violation is still printed. The exception is recorded in
[`security/namespace-exceptions.yaml`][r9], which lists every namespace the
guide lowers below `restricted`. Step 11 adds a second entry, for the probe
namespace `p07-09-old`. The entry for `p07-09-builds` says that the policy of
step 11 holds every container in the namespace to `baseline`, that only the
container named `buildkit` with the pinned image digest is excepted, that the
policy does not limit what that container runs, and that a second policy
refuses an `enforce=privileged` label on other namespaces. The entry also says
what the policy does not check: the command, the node name, the ServiceAccount
name, the image of the other containers and volume types other than
`hostPath`. It acts on new and updated Pods only, and it is a CEL copy of
baseline that can drift.
[Chapter 05.09][r10] explains how that registry is kept honest.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-jenkins
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-registry
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-builds
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: baseline
    pod-security.kubernetes.io/warn: baseline
```

The script also applies a `netpol.yaml`, which sets default-deny ingress in
the three namespaces and opens only the paths the lab uses. The Jenkins
controller accepts connections from the builds namespace on ports 8080 and
50000. The registry accepts them from the builds namespace on port 5000.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-jenkins}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-agents, namespace: p07-09-jenkins}
spec:
  podSelector:
    matchLabels: {app.kubernetes.io/component: jenkins-controller}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 50000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-registry}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-builds, namespace: p07-09-registry}
spec:
  podSelector:
    matchLabels: {app: registry}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
      ports:
        - {protocol: TCP, port: 5000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-builds}
spec:
  podSelector: {}
  policyTypes: [Ingress]
```

Apply both files, then check the labels. The `wc -l` counts the lines of
output from the policy apply.

```bash
kubectl apply -f namespaces.yaml
kubectl apply -f netpol.yaml 2>&1 | wc -l
kubectl get ns p07-09-jenkins p07-09-registry p07-09-builds -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/warn
```

<!-- gate: output -->
```
namespace/p07-09-jenkins created
namespace/p07-09-registry created
namespace/p07-09-builds created
```

<!-- gate: output -->
```
5
```

<!-- gate: output -->
```
NAME              STATUS   AGE   ENFORCE      WARN
p07-09-jenkins    Active   1s    restricted   restricted
p07-09-registry   Active   1s    restricted   restricted
p07-09-builds     Active   1s    privileged   baseline
```

The registry is a single-replica Deployment at `restricted`, with the same
[baseline](../01-core-workloads/01-pods.md#baseline) as any workload in this
guide: a dedicated ServiceAccount with
automount off, a RuntimeDefault seccomp profile, no escalation, no
capabilities, a read-only root filesystem and writable paths from `emptyDir`.
It serves HTTP with htpasswd authentication. The script creates the htpasswd
entry with `htpasswd -B` from the `httpd:2.4-alpine` image, stores it in the
`registry-htpasswd` Secret, and creates the `registry-push` Secret in the
builds namespace. That Secret holds a Docker `config.json`, a username and a
password. The password is generated and is never printed. These are the
commands, and the ServiceAccount that the agent Pods use, with its token
not mounted:

```bash
kubectl -n p07-09-registry create secret generic registry-htpasswd --from-file=htpasswd
kubectl -n p07-09-builds create serviceaccount p07-09-agent
kubectl -n p07-09-builds patch serviceaccount p07-09-agent -p '{"automountServiceAccountToken":false}'
kubectl -n p07-09-builds create secret generic registry-push --from-file=config.json --from-literal=username=ci-pusher --from-file=password=password.txt
```

```yaml
apiVersion: v1
kind: ServiceAccount
metadata: {name: registry, namespace: p07-09-registry}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: registry, namespace: p07-09-registry}
spec:
  replicas: 1
  selector:
    matchLabels: {app: registry}
  template:
    metadata:
      labels: {app: registry}
    spec:
      serviceAccountName: registry
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: registry
          # registry 3.1.4, pinned by digest
          image: registry:3@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a
          ports: [{containerPort: 5000}]
          env:
            - {name: REGISTRY_AUTH, value: htpasswd}
            - {name: REGISTRY_AUTH_HTPASSWD_REALM, value: lab}
            - {name: REGISTRY_AUTH_HTPASSWD_PATH, value: /auth/htpasswd}
          readinessProbe:
            tcpSocket: {port: 5000}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: data, mountPath: /var/lib/registry}
            - {name: auth, mountPath: /auth, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
        - name: auth
          secret: {secretName: registry-htpasswd}
---
apiVersion: v1
kind: Service
metadata: {name: registry, namespace: p07-09-registry}
spec:
  selector: {app: registry}
  ports: [{port: 5000, targetPort: 5000}]
```

```bash
kubectl apply -f registry.yaml
kubectl -n p07-09-registry rollout status deploy/registry --timeout=180s
kubectl -n p07-09-builds get secret registry-push -o json | jq -c '{name: .metadata.name, keys: (.data|keys)}'
```

<!-- gate: output -->
```
serviceaccount/registry created
deployment.apps/registry created
service/registry created
```

<!-- gate: output -->
```
Waiting for deployment "registry" rollout to finish: 0 of 1 updated replicas are available...
deployment "registry" successfully rolled out
```

<!-- gate: output -->
```
{"name":"registry-push","keys":["config.json","password","username"]}
```

The script forwards the registry Service to `127.0.0.1:15000` in the
background. It then asks the registry for `/v2/` with and without the
credential. Without it the registry must refuse. With it the registry must
answer.

```bash
curl -s -m 5 -o /dev/null -w 'no credential: HTTP %{http_code}\n' http://127.0.0.1:15000/v2/
curl -s -m 5 -o /dev/null -w 'with credential: HTTP %{http_code}\n' -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/
```

<!-- gate: output -->
```
no credential: HTTP 401
```

<!-- gate: output -->
```
with credential: HTTP 200
```

This lab serves plain HTTP with htpasswd, which is enough to show the
credential works. A production registry needs TLS. The
[registry documentation][r11]
covers the TLS and authentication options.

#### Step 4: the builder against each Pod Security level (deliberate failures)

The builder is the rootless BuildKit container. The upstream example Pod for
rootless BuildKit sets seccomp and AppArmor to `Unconfined`, runs as UID and
GID 1000, and passes `--oci-worker-no-process-sandbox`. The
[upstream example][r12]
shows the full Pod. The
[rootless guide][r13]
says the flag is discouraged, and explains why. The
[Pod Security Standards][r14]
say that `baseline` forbids an explicit `Unconfined` seccomp profile, and that
`restricted` requires `RuntimeDefault` or `Localhost`.

The fragment below is the builder container's `securityContext` as the lab
script writes it. It is a fragment, not a manifest, so it has no `kind:`. It
is not a Pod you apply. The unconfined profiles make it fail the baseline, and
this chapter does not allow an insecure block: the insecure-on-purpose marker
is reserved for the Part 05 and Part 18 labs. The script builds three probe
Pods from this fragment, with `allowPrivilegeEscalation` set to `true` or
`false`, and runs them in `p07-09-jenkins` and `p07-09-builds`.

```yaml
# a fragment: the builder container's securityContext
securityContext:
  allowPrivilegeEscalation: true      # false in the second probe
  readOnlyRootFilesystem: true
  capabilities: {drop: ["ALL"], add: ["SETUID", "SETGID"]}
  seccompProfile: {type: Unconfined}
  appArmorProfile: {type: Unconfined}
```

The first probe runs in the restricted namespace. The server dry run refuses
it. The second runs in the builds namespace, where the server admits it with a
baseline warning. The third turns escalation off, which the rootless builder
cannot survive.

```bash
kubectl apply --dry-run=server -f probe-restricted.yaml
kubectl apply -f probe-esc.yaml
kubectl apply -f probe-noesc.yaml
kubectl -n p07-09-builds get pods -l app=builder-probe
echo "--- probe-esc (allowPrivilegeEscalation true)"; kubectl -n p07-09-builds logs probe-esc | head -5
echo "--- probe-noesc (allowPrivilegeEscalation false)"; kubectl -n p07-09-builds logs probe-noesc | head -5
```

<!-- gate: output -->
```
Error from server (Forbidden): error when creating "probe-restricted.yaml": pods "probe-restricted" is forbidden: violates PodSecurity "restricted:latest": forbidden AppArmor profile (container "buildkit" must not set AppArmor profile type to "Unconfined"), allowPrivilegeEscalation != false (container "buildkit" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "buildkit" must not include "SETGID", "SETUID" in securityContext.capabilities.add), seccompProfile (container "buildkit" must not set securityContext.seccompProfile.type to "Unconfined")
```

<!-- gate: output -->
```
Warning: would violate PodSecurity "baseline:latest": forbidden AppArmor profile (container "buildkit" must not set AppArmor profile type to "Unconfined"), seccompProfile (container "buildkit" must not set securityContext.seccompProfile.type to "Unconfined")
pod/probe-esc created
```

<!-- gate: output -->
```
Warning: would violate PodSecurity "baseline:latest": forbidden AppArmor profile (container "buildkit" must not set AppArmor profile type to "Unconfined"), seccompProfile (container "buildkit" must not set securityContext.seccompProfile.type to "Unconfined")
pod/probe-noesc created
```

<!-- gate: output -->
```
NAME          READY   STATUS      RESTARTS   AGE
probe-esc     0/1     Completed   0          6s
probe-noesc   0/1     Error       0          6s
```

<!-- gate: output -->
```
--- probe-esc (allowPrivilegeEscalation true)
0
         0       1000          1
         1     100000      65536
```

<!-- gate: output -->
```
--- probe-noesc (allowPrivilegeEscalation false)
[rootlesskit:parent] error: failed to setup UID/GID map: newuidmap 20 [0 1000 1 1 100000 65536] failed: newuidmap: Could not set caps
: exit status 1
```

The probe runs `id -u` and prints `/proc/self/uid_map`. Each line of the map
has three numbers: the first ID inside the user namespace, the first ID
outside it, and how many IDs are mapped. With escalation allowed, the probe
sees UID 0 inside the namespace. ID 0 maps to host ID 1000, and IDs 1 to
65536 map to the range from 100000. With escalation off, `newuidmap` cannot
set the map at all. The script ends the step with its own check:

<!-- gate: output -->
```
check: the rootless builder maps a user namespace when escalation is allowed: ok
```

The namespace is the boundary. `restricted` refuses the builder's shape and
`privileged` admits it only with a warning. The registry entry for
`p07-09-builds` says that a ValidatingAdmissionPolicy narrows the namespace to
the pinned builder, which it identifies by its container name and its image
digest. Step 11 shows what that policy refuses and what it still admits.

#### Step 5: the chart, the digest check, the values file

The script pulls the chart with `helm pull`, then compares the tarball's
SHA-256 with the digest the chart repository publishes for version 5.15.20
and with the pin in the script. The published digest is
`sha256:4de87517d4a04b4fe54471968da9dc83cab59d10e6a640f2a1028139a25d818f`.
The script removes the tarball and stops if either comparison fails. The check
prints one line:

<!-- gate: output -->
```
chart jenkins 5.15.20: sha256 4de87517d4a04b4f... matches the index and the pin
```

The values file is complete. It sets what the chart leaves open. The chart's
own defaults already give the controller a UID of 1000, a read-only root
filesystem, no capabilities and a RuntimeDefault seccomp profile, so the file
does not repeat them. The job itself comes from
[`jobs.yaml`][r15], which the install
passes with `--set-file`.

```yaml
# Helm values for the jenkins/jenkins chart 5.15.20 (Jenkins LTS 2.580.3), 07.09.
# The controller is configured as code: no step below needs the web UI. The
# chart's own defaults already give the controller the guide's baseline (UID
# 1000, read-only root filesystem, no capabilities, RuntimeDefault seccomp);
# the lines here set what the chart leaves open: the image digest, a capped
# heap, the plugin pins, and where agent Pods run.
controller:
  image:
    # tag jdk25 of 2.580.3, pinned by digest
    tag: "2.580.3-jdk25@sha256:4d85f6cf5a8939647921564952d12a5a761f32a3bc520c2f4e5c3cafa7ea660f"
    pullPolicy: IfNotPresent
  numExecutors: 0              # builds never run on the controller
  testEnabled: false
  javaOpts: "-Xms256m -Xmx768m"
  resources:
    requests: {cpu: 250m, memory: 1Gi}
    limits: {memory: 1536Mi}
  probes:
    startupProbe:              # the chart allows 2 minutes; a controller with plugins needs more
      failureThreshold: 60
      periodSeconds: 10
      timeoutSeconds: 5
      httpGet:
        path: /login
        port: http
  installPlugins:              # top-level plugins pinned; see the chapter on dependencies
    - kubernetes:4568.v451eb_61b_83ea_
    - workflow-aggregator:608.v67378e9d3db_1
    - git:5.11.1
    - configuration-as-code:2160.v83dd55ee0c65
    - job-dsl:3759.v91c1108cc4dd
  sidecars:
    configAutoReload:          # reloads the JCasC ConfigMaps without a restart
      image:
        tag: "2.18.0@sha256:50fd64ea92f7b1091c221f5185db7566ef27e39e63277ff14cec5c1bed3b41c9"
      resources:
        requests: {cpu: 10m, memory: 64Mi}
        limits: {memory: 128Mi}
  JCasC:
    defaultConfig: true
    configScripts:
      system: |
        jenkins:
          systemMessage: "07.09 lab: this controller is configured as code"
      # the job comes from jobs.yaml (helm --set-file), the Jenkinsfile from a ConfigMap
persistence:
  size: 2Gi
  volumes:
    - name: jenkinsfile
      configMap:
        name: jenkinsfile
  mounts:
    - name: jenkinsfile
      mountPath: /var/jenkins_jobs
      readOnly: true
agent:
  namespace: p07-09-builds     # agent Pods are created here, not next to the controller
  restrictedPssSecurityContext: true
  image:
    tag: "3398.v6017b_7079644-1-jdk25@sha256:347facce94e4964de97e31a73bdeb70357c9360ff535a21d93d1e206c8210fff"
```

The file is in
[`examples/bookstore/ci/jenkins/values.yaml`][r16].
Four points about it:

- `numExecutors: 0` means no build runs on the controller. Jenkins' guidance
  is to build on agents, and the
  [controller isolation page][r17]
  explains why.
- The heap is capped at 768 MiB with `-Xms256m -Xmx768m`, inside a 1536 Mi
  memory limit. The footprint section measures the controller under that limit.
- The startup probe allows 60 attempts ten seconds apart, which is ten
  minutes, against the chart's two. This is a precaution. On the runner the
  install returned 47 seconds after it started, so the raise was not needed
  in the recorded run.
- `agent.namespace` tells the chart where agent Pods run. The chart then
  creates a Role named `schedule-agents` in that namespace and binds it to the
  controller's ServiceAccount. The chart's values file is
  [here][r18].

The job file is short enough to show whole. Job DSL reads it, and the job's
pipeline script is the Jenkinsfile that the ConfigMap mounts at
`/var/jenkins_jobs`. Creating the job needs no click in the web interface.

```yaml
jobs:
  - script: |
      pipelineJob('catalog-ci') {
        description('07.09: test, rootless build, push, record the digest')
        definition {
          cps {
            script(new File('/var/jenkins_jobs/Jenkinsfile').text)
            sandbox(true)
          }
        }
      }
```

The script creates the ConfigMap from the Jenkinsfile in the repository, and
then installs the chart with the values file and the job. The `--wait` flag
holds the command until the controller is ready, up to nine minutes.

```bash
kubectl -n p07-09-jenkins create configmap jenkinsfile --from-file=Jenkinsfile=full-guide/examples/bookstore/ci/jenkins/Jenkinsfile
helm upgrade --install j ./jenkins-5.15.20.tgz -n p07-09-jenkins -f values.yaml --set-file controller.JCasC.configScripts.jobs=jobs.yaml --wait --timeout 9m 2>&1 | grep -E '^(NAME|STATUS|REVISION|Release|Error)'
kubectl -n p07-09-jenkins get pods,pvc
kubectl -n p07-09-jenkins get pod j-jenkins-0 -o json | jq -r '.spec.containers[] | "\(.name): image \(.image | split("@")[1][0:19])... readOnlyRootFilesystem=\(.securityContext.readOnlyRootFilesystem) allowPrivilegeEscalation=\(.securityContext.allowPrivilegeEscalation) seccomp=\(.securityContext.seccompProfile.type) drop=\(.securityContext.capabilities.drop // [] | join(","))"'
kubectl -n p07-09-jenkins exec j-jenkins-0 -c jenkins -- printenv JAVA_OPTS
```

<!-- gate: output -->
```
Release "j" does not exist. Installing it now.
NAME: j
NAMESPACE: p07-09-jenkins
STATUS: deployed
REVISION: 1
```

The `helm` command returned 47 seconds after the install started.

<!-- gate: output -->
```
NAME              READY   STATUS    RESTARTS   AGE
pod/j-jenkins-0   2/2     Running   0          49s

NAME                              STATUS   VOLUME                                     CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
persistentvolumeclaim/j-jenkins   Bound    pvc-24aeb8c1-dbb1-4dc8-98c7-d3856be32f52   2Gi        RWO            standard       <unset>                 49s
```

<!-- gate: output -->
```
jenkins: image sha256:4d85f6cf5a89... readOnlyRootFilesystem=true allowPrivilegeEscalation=false seccomp=RuntimeDefault drop=ALL
config-reload: image sha256:50fd64ea92f7... readOnlyRootFilesystem=true allowPrivilegeEscalation=false seccomp=RuntimeDefault drop=ALL
```

<!-- gate: output -->
```
-Dcasc.reload.token=j-jenkins-0 -Xms256m -Xmx768m
```

The two containers of the controller Pod, `jenkins` and `config-reload`, both
run with a read-only root filesystem, no escalation, the RuntimeDefault seccomp
profile and every capability dropped. The `JAVA_OPTS` line shows the heap
settings reached the running process.

#### Step 6: what the running controller says it was configured with

The script reaches the controller through a port-forward on `127.0.0.1:18080`
and calls its API with `jcurl`, a `curl` wrapper that supplies the admin
credential. Read the configuration back from the running controller, not from
the files.

```bash
jcurl "$J/api/json?tree=description,numExecutors,mode" | jq -c .
jcurl "$J/job/catalog-ci/api/json?tree=name,description,buildable" | jq -c .
kubectl -n p07-09-jenkins get cm j-jenkins-jenkins-jcasc-config -o jsonpath='{.data.jcasc-default-config\.yaml}' | grep -E 'namespace:|restrictedPssSecurityContext|jenkinsUrl|jenkinsTunnel|idleMinutes|serverUrl'
jcurl "$J/pluginManager/api/json?depth=1&tree=plugins[shortName,version]" | jq -r '.plugins | length as $n | "installed plugins: \($n)", (.[] | select(.shortName | IN("kubernetes","workflow-aggregator","git","configuration-as-code","job-dsl","credentials","workflow-job")) | "\(.shortName):\(.version)")' | sort
```

<!-- gate: output -->
```
{"_class":"hudson.model.Hudson","mode":"NORMAL","numExecutors":0,"description":"07.09 lab: this controller is configured as code"}
```

<!-- gate: output -->
```
{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowJob","description":"07.09: test, rootless build, push, record the digest","name":"catalog-ci","buildable":true}
```

<!-- gate: output -->
```
      jenkinsUrl: "http://j-jenkins.p07-09-jenkins.svc.cluster.local:8080"
      jenkinsTunnel: "j-jenkins-agent.p07-09-jenkins.svc.cluster.local:50000"
      namespace: "p07-09-builds"
      restrictedPssSecurityContext: true
      serverUrl: "https://kubernetes.default"
          namespace: "p07-09-builds"
          idleMinutes: 0
```

<!-- gate: output -->
```
configuration-as-code:2160.v83dd55ee0c65
credentials:1526.v40935b_b_7199d
git:5.11.1
installed plugins: 72
job-dsl:3759.v91c1108cc4dd
kubernetes:4568.v451eb_61b_83ea_
workflow-aggregator:608.v67378e9d3db_1
workflow-job:1624.ve973eb_34e031
```

The controller reports `numExecutors` of 0 and the system message from the
values file. The job `catalog-ci` exists, created by Job DSL from
`jobs.yaml`. The cloud settings come from the chart's default
configuration: the agent namespace, the controller's URL, the tunnel that
agents use, and `restrictedPssSecurityContext: true`. The `idleMinutes: 0`
line means an agent is not kept idle after its build.

The last command lists the installed plugins. The values file pins five of
them. The count is 70, because each pinned plugin brings its dependencies,
and `installLatestPlugins: true` lets those dependencies float to their latest
versions. The pins fix the top-level plugins only. The list this step prints
is the record to keep and review, since a rebuild may resolve the dependencies
to other versions.

`restrictedPssSecurityContext: true` is a setting of the Kubernetes plugin.
For each agent container and init container, the plugin fills in four fields
when the Pod template leaves them unset: `allowPrivilegeEscalation: false`,
`runAsNonRoot: true`, a RuntimeDefault seccomp profile, and `drop: ALL` for
capabilities. The source of the
[injector][r19]
shows that it never overrides a field the Pod spec sets. It does not set
`readOnlyRootFilesystem`, so a read-only root is not added for the agent.
A template that needs one must set it.

The controller is up and configured. The build, the image it pushes and the
digest check come next. The builder itself is covered in chapter
[07.08](08-image-builds-and-registry-operations.md).

[r1]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51041497859
[r2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/50898273244
[r3]: ../examples/security-lab/labs/07-09.sh
[r4]: ../examples/security-lab/evidence/07-09.txt
[r5]: ../examples/security-lab/labs/07-09-gitlab.sh
[r7]: https://docs.gitlab.com/install/requirements/
[r8]: ../00-foundations/07-local-cluster-setup.md
[r9]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/blob/main/security/namespace-exceptions.yaml
[r10]: ../05-security/09-running-security-on-a-platform-team.md
[r11]: https://distribution.github.io/distribution/about/configuration/
[r12]: https://github.com/moby/buildkit/blob/v0.35.2/examples/kubernetes/pod.rootless.yaml
[r13]: https://github.com/moby/buildkit/blob/v0.35.2/docs/rootless.md
[r14]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[r15]: ../examples/bookstore/ci/jenkins/jobs.yaml
[r16]: ../examples/bookstore/ci/jenkins/values.yaml
[r17]: https://www.jenkins.io/doc/book/security/controller-isolation/
[r18]: https://github.com/jenkinsci/helm-charts/blob/main/charts/jenkins/values.yaml
[r19]: https://github.com/jenkinsci/kubernetes-plugin/blob/4568.v451eb_61b_83ea_/src/main/java/org/csanchez/jenkins/plugins/kubernetes/RestrictedPssSecurityContextInjector.java

#### The Jenkinsfile

The pipeline is a declarative Jenkinsfile in the guide's examples,
`full-guide/examples/bookstore/ci/jenkins/Jenkinsfile`. The file's header says
it runs the build-test and image stages of [07.03](03-cicd-pipeline.md) on a
Jenkins whose agents are Pods. Each build gets one agent Pod, and the Pod is
deleted when the build ends.

The file is shown here in pieces. The stages that the Jenkinsfile carries over
from 07.03 are the vet and test step, the rootless image build, the push to
the registry, and the recording of the digest. The secrets, SAST, SCA, signing
and DAST stages of 07.03 are not run in Jenkins. A build that passes here has
not passed those gates. Chapter 07.03 is where they are taught.

The agent is declared with the `kubernetes` block. The YAML string inside it
is the Pod. Its first two lines are `apiVersion: v1` and `kind: Pod`. The
piece below leaves them out, because a bare `kind:` line in a non-YAML fence
would be read as a manifest by the guide's gates, and the file in the
repository has them. The Pod runs under the `p07-09-agent` ServiceAccount, and
it does not mount that ServiceAccount's token:

```groovy
pipeline {
  agent {
    kubernetes {
      defaultContainer 'jnlp'
      yaml '''
      # ... apiVersion: v1 and kind: Pod, as in the file
spec:
  serviceAccountName: p07-09-agent
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: jnlp
      image: jenkins/inbound-agent:3398.v6017b_7079644-1-jdk25@sha256:347facce94e4964de97e31a73bdeb70357c9360ff535a21d93d1e206c8210fff
      env:
        - name: HOME
          value: /home/jenkins
        - name: REG_USER
          valueFrom:
            secretKeyRef: {name: registry-push, key: username}
        - name: REG_PASS
          valueFrom:
            secretKeyRef: {name: registry-push, key: password}
      resources:
        requests: {cpu: 100m, memory: 256Mi}
        limits: {memory: 384Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: home, mountPath: /home/jenkins}
    - name: go
      image: golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674
      command: ["sleep", "86400"]
      env:
        - {name: HOME, value: /tmp}
        - {name: GOCACHE, value: /tmp/go-cache}
        - {name: GOMODCACHE, value: /tmp/go-mod}
        - {name: CGO_ENABLED, value: "0"}
      resources:
        requests: {cpu: 250m, memory: 512Mi}
        limits: {memory: 1Gi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
    - name: buildkit
      image: moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585
      command: ["sleep", "86400"]
      env:
        - {name: BUILDKITD_FLAGS, value: "--oci-worker-no-process-sandbox"}
        - {name: DOCKER_CONFIG, value: /home/user/.docker}
        - {name: XDG_RUNTIME_DIR, value: /run/user/1000}
      resources:
        requests: {cpu: 250m, memory: 512Mi}
        limits: {memory: 1Gi}
      securityContext:
        runAsUser: 1000
        runAsGroup: 1000
        readOnlyRootFilesystem: true
        allowPrivilegeEscalation: true   # no_new_privs would stop newuidmap/newgidmap gaining their file capabilities
        capabilities:
          drop: ["ALL"]
          add: ["SETUID", "SETGID"]      # newuidmap needs both to write the ID maps
        seccompProfile:
          type: Unconfined
        appArmorProfile:
          type: Unconfined
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: run, mountPath: /run/user/1000}
        - {name: rootlesskit-tmp, mountPath: /home/user/.local/tmp}
        - {name: buildkit-state, mountPath: /home/user/.local/share/buildkit}
        - {name: registry-auth, mountPath: /home/user/.docker, readOnly: true}
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: home, emptyDir: {}}
    - {name: run, emptyDir: {}}
    - {name: rootlesskit-tmp, emptyDir: {}}
    - {name: buildkit-state, emptyDir: {}}
    - name: registry-auth
      secret:
        secretName: registry-push
        items:
          - {key: config.json, path: config.json}
'''
    }
  }
  options {
    timeout(time: 25, unit: 'MINUTES')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '5'))
  }
  environment {
    // A commit of the public repository, so the build is repeatable.
    COMMIT = '9785fb085b529b7dd50eb13233d5c85a671b0d4b'
    SRC = 'src/full-guide/examples/bookstore/app/catalog'
    REG = 'registry.p07-09-registry.svc.cluster.local:5000'
    IMAGE = 'bookstore/catalog'
  }
```

The `jnlp` container is the Jenkins agent. Its name is kept for backward
compatibility, and the Kubernetes plugin's README says so. The `go` container
runs the tests and the `buildkit` container runs the build. Every container
except `buildkit` carries the guide's
[baseline](../01-core-workloads/01-pods.md#baseline). `buildkit` needs the
`Unconfined` seccomp and AppArmor profiles, so its namespace runs at
`privileged`. Step 11 shows what that choice costs.

Two details matter for the registry credential. `REG_USER` and `REG_PASS` come
from a Secret named `registry-push`, and the same Secret is mounted at
`/home/user/.docker` for the builder. The credential is in the Pod only. It is
not in the Jenkinsfile.

The stages follow. The checkout stage fetches one commit of the public
repository, so the build does not depend on whatever the default branch holds
that day:

```groovy
  stages {
    stage('checkout') {
      steps {
        container('jnlp') {
          sh '''
            git init -q src
            cd src
            git remote add origin https://github.com/abd-ulbasit/bookstore-kubernetes-guide.git
            git fetch -q --depth 1 origin "$COMMIT"
            git checkout -q FETCH_HEAD
            git log -1 --format='checked out %h'
          '''
        }
      }
    }
    stage('test') {
      steps {
        container('go') {
          dir(env.SRC) {
            sh 'go vet ./... && go test -count=1 -cover ./...'
          }
        }
      }
    }
```

The build stage runs `buildctl-daemonless.sh` in the `buildkit` container. It
pushes the image as `b<build number>` and writes the digest the builder
reports to a file in the workspace:

```groovy
    stage('build and push') {
      steps {
        container('buildkit') {
          dir(env.SRC) {
            sh '''
              buildctl-daemonless.sh build \
                --frontend dockerfile.v0 --local context=. --local dockerfile=. \
                --output "type=image,name=$REG/$IMAGE:b$BUILD_NUMBER,push=true,registry.insecure=true" \
                --metadata-file /tmp/meta.json
              sed -n 's/.*"containerimage.digest": *"\\(sha256:[0-9a-f]*\\)".*/\\1/p' /tmp/meta.json > "$WORKSPACE/digest-from-build.txt"
              echo "built: $(cat "$WORKSPACE/digest-from-build.txt")"
            '''
          }
        }
      }
    }
    stage('record the digest') {
      steps {
        container('jnlp') {
          sh '''
            set +x   # the shell trace would print the expanded password
            curl -fsS -I -u "$REG_USER:$REG_PASS" \
              -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' \
              "http://$REG/v2/$IMAGE/manifests/b$BUILD_NUMBER" | tr -d '\\r' \
              | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' > digest.txt
            echo "registry says: $(cat digest.txt)"
            test -s digest.txt && [ "$(cat digest.txt)" = "$(cat digest-from-build.txt)" ]
            echo "$REG/$IMAGE@$(cat digest.txt)" > image-ref.txt
          '''
          archiveArtifacts artifacts: 'digest.txt,image-ref.txt'
        }
      }
    }
  }
}
```

The `registry.insecure=true` flag is there because the lab registry serves
plain HTTP inside the cluster. It is a lab setting. A real registry should
serve TLS, and the flag should go.

The stage starts with `set +x`. Jenkins runs `sh` steps with the shell trace
on, so without it the build log would show the command with `$REG_PASS`
expanded, and only the masking by the Kubernetes plugin would hide the value.
The chapter calls masking hygiene, not a control, so the stage does not lean on
it.

The `curl -I` in the last stage asks the registry for the manifest's headers
only. The `Docker-Content-Digest` header is the digest the registry stores for
the tag. The stage fails unless that digest equals the one the builder
reported. Step 10 below runs the same comparison by hand.

#### Steps 7 and 8: what the controller and the agent may do

The Jenkins chart creates a Role in the agent namespace when `agent.namespace`
is set. Rendered with `helm template` for chart 5.15.20, it has two rules. The
first allows `get`, `list` and `watch` on pods, pods/exec, pods/log,
persistentvolumeclaims and events. The second allows `create`, `delete`,
`deletecollection`, `patch` and `update` on pods, pods/exec and
persistentvolumeclaims. `deletecollection` on Pods is a real power: the
controller can delete every Pod in the agent namespace in one call. The Role is
bound to the controller's ServiceAccount. In the lab the release is named `j`,
so the Role and its binding are named `j-jenkins-schedule-agents`. The lab does
not print the rules, so this paragraph rests on the rendered chart and not on
the transcript.

The step asks the API server what each ServiceAccount may do, using `kubectl
auth can-i` with `--as`. The controller may create Pods in the builds
namespace. It may not read Secrets there, and it may not create Pods in its
own namespace. The agent ServiceAccount may do neither of the first two
things.

```bash
kubectl auth can-i create pods -n p07-09-builds --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i get secrets -n p07-09-builds --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i create pods -n p07-09-jenkins --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i get secrets -n p07-09-builds --as=system:serviceaccount:p07-09-builds:p07-09-agent
kubectl auth can-i create pods -n p07-09-builds --as=system:serviceaccount:p07-09-builds:p07-09-agent
kubectl -n p07-09-builds get role,rolebinding -o name
```

<!-- gate: output -->
```text
yes
# ...
no
# ...
no
# ...
no
# ...
no
# ...
role.rbac.authorization.k8s.io/j-jenkins-schedule-agents
rolebinding.rbac.authorization.k8s.io/j-jenkins-schedule-agents
```

Read the answers in order. The first is the controller's one permission that
the build needs: it creates the agent Pod. The second and fourth are the
secret reads that the controller and the agent must not have. The third is the
controller's own namespace, where it creates nothing. The fifth is the agent
creating Pods, which it must not do.

The Kubernetes plugin's README sets two security rules for this design. The
first is that people who are not trusted must be denied even read-only access
to the agent namespace. The second is that an agent Pod must not run with a
ServiceAccount that holds permissions in its own namespace. The agent here
meets the second rule: the `can-i` checks show that its ServiceAccount can
neither create Pods nor read Secrets in the builds namespace. The [plugin
README](https://github.com/jenkinsci/kubernetes-plugin/blob/master/README.md)
is the source for both.

The NetworkPolicy is the other half of the boundary, and it covers the
registry. The lab sets a NetworkPolicy on the registry that allows ingress
from the builds namespace. The Jenkins namespace has no allow rule. This
section covers only ingress. Egress from Pods is covered in
[02.06](../02-networking/06-network-policies.md). To test the policy, the lab
runs a probe Pod in each namespace and reads the HTTP status code that its
request returns:

```bash
echo "from p07-09-builds (allowed by the policy; no credential): $(kubectl -n p07-09-builds logs nettest 2>&1 | tail -1)"
echo "from p07-09-jenkins (deliberate, no allow rule): $(kubectl -n p07-09-jenkins logs nettest 2>&1 | tail -1)"
```

<!-- gate: output -->
```text
from p07-09-builds (allowed by the policy; no credential): HTTP 401
# ...
from p07-09-jenkins (deliberate, no allow rule): HTTP 000
```

HTTP 401 from the builds namespace means the request reached the registry and
the registry asked for a credential. The probe sent none, so the registry
refused it. HTTP 000 from the Jenkins namespace means curl got no HTTP
response at all. The policy drops that traffic before the registry sees it.
The password is a second layer, and it does not stand in for the policy.

#### Steps 9 and 10: one build, and the digest read twice

Step 9 starts a build and watches the agent Pod. The trigger is an HTTP
request to Jenkins that answers 201. The lab then polls the builds namespace
and samples the containers' memory every few seconds. The lines below are its
captured output.

<!-- gate: output -->
```text
trigger: HTTP 201

t=8s agent Pods in p07-09-builds: catalog-ci-1-1p1nh-sdqp3-hwqph Pending
t=17s agent Pods in p07-09-builds: catalog-ci-1-1p1nh-sdqp3-hwqph Running
build 1 finished: SUCCESS after 110 seconds
memory held by the agent Pod's containers (anonymous memory, highest of the samples taken every few seconds): jnlp 76 MiB, go 696 MiB, buildkit 472 MiB
the kind node container (docker stats working set), highest sample while the agent Pod ran: 2300 MiB
```

The Pod was Pending at 8 seconds and Running at 17 seconds. The build finished
with SUCCESS after 110 seconds. The agent Pod was gone afterwards. The builds
namespace held no Pods at the next check:

```bash
kubectl -n p07-09-builds get pods
```

<!-- gate: output -->
```text
No resources found in p07-09-builds namespace.
```

The console log from the build shows each stage as a marker. The grep below
picks out the markers and the lines that matter for the result:

```bash
grep -E 'checked out|^\[Pipeline\] \{ \(|ok[[:space:]]+github|coverage:|built: sha256|registry says|Finished:' console.txt | cut -c1-150
```

<!-- gate: output -->
```text
[Pipeline] { (checkout)
+ git log -1 --format=checked out %h
checked out 9785fb0
[Pipeline] { (test)
ok      github.com/bookstore/catalog    0.006s  coverage: 6.2% of statements
[Pipeline] { (build and push)
+ echo 'built: sha256:abc0b1c556153f340668bb4ffe1d7c8c63ec675fd6ec1da75604a29ee86f6105'
built: sha256:abc0b1c556153f340668bb4ffe1d7c8c63ec675fd6ec1da75604a29ee86f6105
[Pipeline] { (record the digest)
registry says: sha256:abc0b1c556153f340668bb4ffe1d7c8c63ec675fd6ec1da75604a29ee86f6105
Finished: SUCCESS
```

The test stage reports 6.2 percent of statements covered. The Jenkinsfile
reports that number and does not fail the build on it, because it sets no
threshold. The stage's job is to show that `go vet` and `go test` run inside
the pipeline.

The memory figures come from a sampling method, and they are not a measurement
of the whole node. For each container of the agent Pod, the lab read anonymous
memory every few seconds and kept the highest sample. The three highs are jnlp
76 MiB, go 696 MiB and buildkit 472 MiB. Their sum is 1244 MiB. Each high can
come from a different sample, so the sum is an upper bound on the Pod's
anonymous memory at any one moment. It is not a peak that was measured at
once. The bound is 1244 MiB, about 1.2 GiB. The node container's working set
peaked at 2300 MiB, and that number covers the whole kind node, with the
control plane, the controller and the registry in it, so it says nothing about
the agent alone.

Step 10 checks the digest from two places that do not share a path. The
artifact file is what the build wrote to the workspace. The registry manifest
is what the registry reports when asked for the tag. The lab reads both, and
then asks the registry for its catalog and for the tags of the repository:

```bash
echo "artifact digest.txt: $(cat digest-artifact.txt)"
echo "registry manifest:   $(cat digest-registry.txt)"
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/_catalog
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/bookstore/catalog/tags/list
```

<!-- gate: output -->
```text
artifact digest.txt: sha256:abc0b1c556153f340668bb4ffe1d7c8c63ec675fd6ec1da75604a29ee86f6105
# ...
registry manifest:   sha256:abc0b1c556153f340668bb4ffe1d7c8c63ec675fd6ec1da75604a29ee86f6105
# ...
{"repositories":["bookstore/catalog"]}
# ...
{"name":"bookstore/catalog","tags":["b1"]}
check: the artifact and the registry agree on one digest: ok
```

Both digests are `sha256:abc0b1c55615...`, and they are equal in full. The
catalog holds one repository and the tag list holds the one tag, `b1`, which
is build 1. The password is read from a file in the lab and is never printed.
The console masks a secret value wherever it appears in build output. In the
third recording the registry user name was three letters long, and the word
"labs" in a log line came out as "****s". That recording is not in the
committed transcript, so the transcript does not show it. The final user name
is `ci-pusher`.

#### Step 11: the namespace level is the boundary (deliberate)

This step is deliberate. It shows that a Pod Security level is a weak boundary
on its own, and that a policy can narrow it. The controller's ServiceAccount
can create Pods in the builds namespace, as the `can-i` result in Step 7
showed. The namespace is at `privileged` because Pod Security has no
per-container exception: the level belongs to the namespace, and the rootless
builder needs the `Unconfined` seccomp and AppArmor profiles on its `buildkit`
container. So the exception has to come from a policy, and it has to be this
one container and no other. Under `privileged` alone, the namespace admits
privileged Pods, so the controller could create one with a host mount and host
networking. The lab shows that Pod first, and the server dry run admits it
with a baseline warning. Build 1, in step 9, ran before any policy existed.
The lab applies the policy after build 1 and runs build 2 under it.

```yaml
# a fragment: what evil.yaml asks for (a Pod named evil in p07-09-builds)
spec:
  hostNetwork: true
  containers:
    - name: c
      image: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
      command: ["sleep", "60"]
      securityContext: {privileged: true}
      volumeMounts: [{name: host, mountPath: /host}]
  volumes:
    - name: host
      hostPath: {path: /}
```

A dry run does not create the Pod, so the step is safe to run. The apply with
`--dry-run=server` and the controller's identity returns the output below.

```bash
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "baseline:latest": host namespaces (hostNetwork=true), hostPath volumes (volume "host"), privileged (container "c" must not set securityContext.privileged=true)
pod/evil created (server dry run)
```

The Pod Security warning is a warning only, and the namespace admits the Pod.
Before it applies the policy, the lab sets up three things that the probes
need later. This is the lab's work, not yours. A Pod named `legacy` asks for
`hostPID`, so that the lab can show what the policy does to a Pod that was
there before it. Two namespaces are for the namespace policy: `p07-09-other`
has no Pod Security level, and `p07-09-old` is already `privileged`.

A probe namespace above `restricted` is still a namespace above `restricted`.
The guide's rule is that every one has an entry in the registry of exceptions
with a reason and an expiry, so `p07-09-old` gets what `p07-09-builds` has: a
manifest with a literal `enforce: privileged` label, which the registry gate
can read, and an entry in
[`security/namespace-exceptions.yaml`][r9]. The entry says that the namespace
exists only for the probes, holds no Pods, and is deleted when the lab ends.
A helper that takes the level as an argument would hide this namespace from
the gate, which reads only literal labels, so the lab writes the manifest out
in full to `old-ns.yaml`. `p07-09-other` has no level above `restricted` and
needs no entry. The lab's `ns_json` function builds it, with an empty level.
The same function is also given `privileged` for dry-run requests that the
policy must refuse, which create nothing. The exit trap deletes both
namespaces.

```yaml
# old-ns.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-old
  labels:
    pod-security.kubernetes.io/enforce: privileged
```

```bash
kubectl apply -f legacy.yaml 2>&1 | grep -v '^Warning'
ns_json p07-09-other "" | kubectl create -f -
kubectl create -f old-ns.yaml
```

<!-- gate: output -->
```text
pod/legacy created
# ...
namespace/p07-09-other created
# ...
namespace/p07-09-old created
```

The lab then applies two ValidatingAdmissionPolicy objects, each with a
binding. The manifest is the whole file, `vap.yaml`, which the lab writes from
its own script. It has 236 lines, so it is shown here in pieces, in the order
of the file. Put together, the pieces are the file. The first piece is the
header comment, the head of the Pod policy and its first group of rules, which
the next paragraph describes. The comment says what the policy does and what
it leaves alone. The policy then defines four variables. `builderDigest` is
the pinned builder's digest. `builders` holds the containers of
`spec.containers` that are named `buildkit` and whose image ends with that
digest. `others` holds every other container: the rest of `spec.containers`,
the init containers and the ephemeral containers. `all` is both lists. With
`failurePolicy: Fail`, an expression that raises an error refuses the Pod. The
`resources` list names `pods` and two subresources through which the
containers of a Pod can change after it exists.

The Pod policy has 23 validations. Each is one CEL expression with a message.
The first one that fails is the one reported, so a refused request names one
rule, even when the Pod breaks several. The first twelve are the Pod Security
`baseline`, applied to every container, init container and ephemeral
container, the builder included: HostProcess, host namespaces, host paths,
host ports, privileged, host fields in probes and hooks, the `/proc` mount,
SELinux and sysctls. The `?` and `orValue` forms read a field that may be
absent without an error, which matters because an error refuses the Pod. The
standard is in [05.02](../05-security/02-pod-security.md), and CEL is in
[05.07](../05-security/07-admission-control-and-policy-as-code.md).

```yaml
# Namespace p07-09-builds: enforce privileged, audit and warn baseline.
#
# Pod Security cannot say "privileged for this one container". Its level is a
# property of the namespace and applies to every Pod in it, so the exception
# for the builder's two Unconfined profiles would open the whole namespace.
# The level stays at privileged and this policy does the narrowing: every
# container, init container and ephemeral container meets the Pod Security
# baseline, every container except the pinned builder also meets the
# restricted rules this lab cares about, and the builder differs only in what
# rootless BuildKit needs.
#
# What the builder is: a container in spec.containers named buildkit whose
# image carries the pinned digest below. Only the digest is compared, so a
# registry mirror that rewrites the host or the repository path still matches.
# The test is
# a suffix match on a string, not a parse of the reference: an image with two
# digests passes it, and the kubelet then refuses to start the container. The
# digest must equal the one in BUILDKIT in 07-09.sh. An init container or an
# ephemeral container is never the builder.
#
# What pinning does not do: it pins the image, not what the container runs.
# Anyone who may create a Pod in this namespace can give the pinned image any
# command and args and get a shell with Unconfined seccomp and AppArmor, the
# two capabilities and allowPrivilegeEscalation true. The rules below are all
# it checks, and anything they do not name is open. Examples: the command,
# args and env, the image of every container except the builder, volumes other
# than hostPath, serviceAccountName, nodeName, priorityClassName, runAsGroup,
# shareProcessNamespace, automountServiceAccountToken, hostAliases, fsGroup and
# supplementalGroups. The boundary is who may create Pods here (the lab grants
# that only to the controller's ServiceAccount, and the policy does not
# enforce it), and one namespace per level of trust.
#
# Where it differs from Pod Security: it does not relax runAsNonRoot, runAsUser
# or procMount for a Pod with hostUsers false, and it has no volume-type allow
# list. The container field hostCgroupNamespace is behind the feature gate
# CgroupNamespacesSupport in Kubernetes 1.38 and absent from 1.37, so that rule
# does nothing on 1.37. The policy acts on new and updated Pods only:
# a Pod that predates it stays, and cannot be updated while it breaks a rule.
#
# The second policy, at the end, keeps the privileged level from spreading: no
# other namespace may be created or labelled enforce=privileged. It does not
# look at a namespace with no enforce label. That namespace takes the cluster's
# Pod Security default, so the policy keeps the level from spreading only where
# that default is baseline or restricted, as on the lab cluster. A stock
# cluster has no default, which means privileged. Read the PodSecurity entry
# in the API server's AdmissionConfiguration to see which one you have.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: p07-09-agent-pods}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        # the last entry matches nothing before Kubernetes 1.38
        resources: ["pods", "pods/ephemeralcontainers", "pods/dynamic"]
  variables:
    - name: builderDigest
      expression: "'@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585'"
    - name: builders
      expression: >-
        object.spec.containers.filter(c,
        c.name == 'buildkit' && c.image.endsWith(variables.builderDigest))
    - name: others
      expression: >-
        object.spec.containers.filter(c,
        !(c.name == 'buildkit' && c.image.endsWith(variables.builderDigest)))
        + (has(object.spec.initContainers) ? object.spec.initContainers : [])
        + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers : [])
    - name: all
      expression: "variables.builders + variables.others"
  validations:
    # Baseline: HostProcess, host namespaces, host paths and ports, privileged.
    - expression: >-
        !object.spec.?securityContext.windowsOptions.hostProcess.orValue(false)
        && variables.all.all(c, !c.?securityContext.windowsOptions.hostProcess.orValue(false))
      message: "agent containers may not be HostProcess containers"
      reason: Forbidden
    - expression: "!object.spec.?hostNetwork.orValue(false)"
      message: "agent Pods may not use the host network"
      reason: Forbidden
    - expression: "!object.spec.?hostPID.orValue(false)"
      message: "agent Pods may not use the host PID namespace"
      reason: Forbidden
    - expression: "!object.spec.?hostIPC.orValue(false)"
      message: "agent Pods may not use the host IPC namespace"
      reason: Forbidden
    - expression: "variables.all.all(c, !c.?hostCgroupNamespace.orValue(false))"
      message: "agent containers may not use the host cgroup namespace"
      reason: Forbidden
    - expression: "!object.spec.?volumes.orValue([]).exists(v, has(v.hostPath))"
      message: "agent Pods may not mount host paths"
      reason: Forbidden
    - expression: "variables.all.all(c, c.?ports.orValue([]).all(p, p.?hostPort.orValue(0) == 0))"
      message: "agent containers may not use host ports"
      reason: Forbidden
    - expression: >-
        variables.all.all(c, [
        c.?livenessProbe.httpGet.host.orValue(''), c.?readinessProbe.httpGet.host.orValue(''),
        c.?startupProbe.httpGet.host.orValue(''), c.?livenessProbe.tcpSocket.host.orValue(''),
        c.?readinessProbe.tcpSocket.host.orValue(''), c.?startupProbe.tcpSocket.host.orValue(''),
        c.?lifecycle.postStart.httpGet.host.orValue(''), c.?lifecycle.preStop.httpGet.host.orValue(''),
        c.?lifecycle.postStart.tcpSocket.host.orValue(''), c.?lifecycle.preStop.tcpSocket.host.orValue('')
        ].all(h, h == ''))
      message: "agent containers may not set a host in a probe or a lifecycle hook"
      reason: Forbidden
    - expression: "variables.all.all(c, !c.?securityContext.privileged.orValue(false))"
      message: "agent containers may not be privileged"
      reason: Forbidden
    # Baseline: /proc, SELinux, sysctls.
    - expression: "variables.all.all(c, c.?securityContext.procMount.orValue('Default') == 'Default')"
      message: "agent containers may not unmask /proc"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.seLinuxOptions.type.orValue('')
        in ['', 'container_t', 'container_init_t', 'container_kvm_t', 'container_engine_t']
        && object.spec.?securityContext.seLinuxOptions.user.orValue('') == ''
        && object.spec.?securityContext.seLinuxOptions.role.orValue('') == ''
        && variables.all.all(c,
        c.?securityContext.seLinuxOptions.type.orValue('')
        in ['', 'container_t', 'container_init_t', 'container_kvm_t', 'container_engine_t']
        && c.?securityContext.seLinuxOptions.user.orValue('') == ''
        && c.?securityContext.seLinuxOptions.role.orValue('') == '')
      message: "SELinux: only the standard container types, and no user or role"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.sysctls.orValue([]).all(s, s.name in [
        'kernel.shm_rmid_forced', 'net.ipv4.ip_local_port_range',
        'net.ipv4.ip_unprivileged_port_start', 'net.ipv4.tcp_syncookies',
        'net.ipv4.ping_group_range', 'net.ipv4.ip_local_reserved_ports',
        'net.ipv4.tcp_keepalive_time', 'net.ipv4.tcp_fin_timeout',
        'net.ipv4.tcp_keepalive_intvl', 'net.ipv4.tcp_keepalive_probes',
        'net.ipv4.tcp_rmem', 'net.ipv4.tcp_wmem',
        'net.ipv4.tcp_slow_start_after_idle', 'net.ipv4.tcp_notsent_lowat'])
      message: "agent Pods may set only the safe sysctls"
      reason: Forbidden
```

The next five rules are about seccomp and AppArmor. The Pod-level profile is
never `Unconfined`, and an AppArmor annotation may name only the runtime
default or a local profile. Every container except the builder needs a seccomp
profile of `RuntimeDefault` or `Localhost`, its own or else the Pod's, and may
not set AppArmor to `Unconfined`. The builder is not in the `others` list, so
it is the one container that may set both to `Unconfined`.

```yaml
    # Seccomp and AppArmor: the Pod-level profile is never Unconfined, and
    # only the builder may set Unconfined on itself.
    - expression: "object.spec.?securityContext.seccompProfile.type.orValue('') != 'Unconfined'"
      message: "the Pod-level seccomp profile may not be Unconfined"
      reason: Forbidden
    - expression: "object.spec.?securityContext.appArmorProfile.type.orValue('') != 'Unconfined'"
      message: "the Pod-level AppArmor profile may not be Unconfined"
      reason: Forbidden
    - expression: >-
        !object.?metadata.annotations.orValue({}).exists(k,
        k.startsWith('container.apparmor.security.beta.kubernetes.io/')
        && !(object.metadata.annotations[k] == 'runtime/default'
        || object.metadata.annotations[k].startsWith('localhost/')))
      message: "an AppArmor annotation may name only runtime/default or localhost/*"
      reason: Forbidden
    - expression: >-
        variables.others.all(c,
        c.?securityContext.seccompProfile.type.orValue(
        object.spec.?securityContext.seccompProfile.type.orValue(''))
        in ['RuntimeDefault', 'Localhost'])
      message: "seccomp must be RuntimeDefault or Localhost, the pinned builder excepted"
      reason: Forbidden
    - expression: >-
        variables.others.all(c,
        c.?securityContext.appArmorProfile.type.orValue('RuntimeDefault') != 'Unconfined')
      message: "AppArmor may not be Unconfined, the pinned builder excepted"
      reason: Forbidden
```

The last group covers capabilities, privilege escalation and the user. A
container other than the builder may add no capability. The builder may add
only SETUID and SETGID. Every container drops ALL. A container other than the
builder must set `allowPrivilegeEscalation` to false, while the builder may
leave it true, which step 4 showed it needs. The last two rules hold every
container, the builder too: `runAsNonRoot` is true, its own or else the Pod's,
and no container runs as user 0.

```yaml
    # Capabilities: nothing added except the builder's two.
    - expression: >-
        variables.others.all(c,
        size(c.?securityContext.capabilities.add.orValue([])) == 0)
      message: "no capability may be added, the pinned builder excepted"
      reason: Forbidden
    - expression: >-
        variables.builders.all(c,
        c.?securityContext.capabilities.add.orValue([]).all(x, x in ['SETUID', 'SETGID']))
      message: "the pinned builder may add only SETUID and SETGID"
      reason: Forbidden
    - expression: >-
        variables.all.all(c,
        'ALL' in c.?securityContext.capabilities.drop.orValue([]))
      message: "agent containers must drop ALL capabilities"
      reason: Forbidden
    # Restricted style, for every container except the builder.
    - expression: >-
        variables.others.all(c,
        c.?securityContext.allowPrivilegeEscalation.orValue(true) == false)
      message: "allowPrivilegeEscalation must be false, the pinned builder excepted"
      reason: Forbidden
    # Non-root, for every container including the builder.
    - expression: >-
        variables.all.all(c,
        c.?securityContext.runAsNonRoot.orValue(
        object.spec.?securityContext.runAsNonRoot.orValue(false)))
      message: "every container needs runAsNonRoot true, its own or the Pod's"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.runAsUser.orValue(1) != 0
        && variables.all.all(c, c.?securityContext.runAsUser.orValue(1) != 0)
      message: "no container may run as user 0"
      reason: Forbidden
```

The binding limits the policy to the builds namespace, selected by the
`kubernetes.io/metadata.name` label. `Deny` makes the policy refuse requests,
and `Audit` adds the failure to the audit event of the request. That leaves a
trace for whoever reads the audit log, but only on a cluster that has an audit
policy. The lab's kind cluster has none, so no event was recorded.

```yaml
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p07-09-agent-pods}
spec:
  policyName: p07-09-agent-pods
  validationActions: [Deny, Audit]
  matchResources:
    namespaceSelector:
      matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
```

The second policy keeps the `privileged` level from spreading. It applies to a
namespace when it is created or updated, and it refuses a namespace that
carries `enforce=privileged` unless the namespace is `p07-09-builds`. A
namespace that is already privileged may still be updated, so the policy does
not lock out a namespace that existed before it. Its binding has no namespace
selector, because the objects it matches are the namespaces themselves.

The policy looks only at an explicit `enforce=privileged` label. A namespace
with no `enforce` label takes the cluster's Pod Security default, and the
policy admits it (the probe `ns-create-unlabelled` below). So the policy keeps
`privileged` from spreading only where that default is `baseline` or
`restricted`. The lab cluster sets `restricted`. A stock cluster sets nothing,
and the default is then `privileged`: in a trial on a stock kind cluster of
Kubernetes 1.37.0, which is not part of the recorded lab, a namespace with no
label admitted a privileged Pod that used the host PID namespace. Before you
rely on the policy, read the `PodSecurity` entry in the API server's
`AdmissionConfiguration` and check its `defaults.enforce`
([the configuration page][u-psacfg]). Where the default is `privileged`,
change the expression so that a namespace must carry an `enforce` label of
`baseline` or `restricted`, and probe the change.

```yaml
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: p07-09-privileged-namespaces}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["namespaces"]
  validations:
    # A namespace that is already privileged may still be updated.
    - expression: >-
        object.metadata.?labels['pod-security.kubernetes.io/enforce'].orValue('') != 'privileged'
        || object.metadata.name == 'p07-09-builds'
        || (oldObject != null
        && oldObject.metadata.?labels['pod-security.kubernetes.io/enforce'].orValue('') == 'privileged')
      message: "only p07-09-builds may be labelled enforce=privileged"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p07-09-privileged-namespaces}
spec:
  policyName: p07-09-privileged-namespaces
  validationActions: [Deny, Audit]
```

What counts as the builder? A container in `spec.containers` that is named
`buildkit` and whose image ends in the pinned digest. An init container or an
ephemeral container is never the builder, even with that name and that image.
Only the digest is compared, so a registry mirror that rewrites the host or
the repository path still matches. The tag is never read, but no probe varies
it. The test is a suffix match on a string, and it does not
parse the reference. In a dry run on Kubernetes 1.37.0, which is not part of
the recorded lab, the API server admitted a Pod named `buildkit` with two
digests in its image (`name@sha256:...@sha256:<pinned>`). The kubelet then
refuses to start such a container with `InvalidImageName`, so this is not a
bypass, but the safety rests on the kubelet's parser and not on the policy. To
allow exactly one `@`, match the image with a regular expression. What does
the builder do that the others may not? It
sets seccomp to `Unconfined`, it sets the AppArmor field to `Unconfined`, it
sets `allowPrivilegeEscalation` to true, and it adds SETUID and SETGID, and
nothing else. Every other rule applies to it as it does to the rest.

Ephemeral containers are added through the `ephemeralcontainers` subresource
of a Pod, and the [ephemeral containers page][u-eph] warns that some security
policies do not recognise them. The policy lists the subresource, and the
whole Pod arrives as `object` on that request, so a debug container meets the
same rules. The `pods/dynamic` entry matches nothing before Kubernetes 1.38:
the subresource exists only with the alpha `DynamicContainers` gate, and the
API server of 1.37 does not list it, although it accepts the entry. The rule
for `hostCgroupNamespace` is in the same position, because that container
field is behind the `CgroupNamespacesSupport` feature gate in 1.38 and
absent from 1.37, so on 1.37 the rule does nothing.

The digest in the policy must be the one that the lab pins for the builder
image. The lab stops before it applies the policy if the digest in `vap.yaml`
is not the digest of `BUILDKIT`, and it prints the line below when they agree.

<!-- gate: output -->
```text
the builder digest in vap.yaml equals the one in BUILDKIT
```

Apply the policy, then read back the digest that the cluster holds:

```bash
kubectl apply -f vap.yaml
```

<!-- gate: output -->
```text
validatingadmissionpolicy.admissionregistration.k8s.io/p07-09-agent-pods created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p07-09-agent-pods created
validatingadmissionpolicy.admissionregistration.k8s.io/p07-09-privileged-namespaces created
validatingadmissionpolicybinding.admissionregistration.k8s.io/p07-09-privileged-namespaces created
```

```bash
kubectl get validatingadmissionpolicy p07-09-agent-pods -o jsonpath='{.spec.variables[0].expression}{"\n"}'
```

<!-- gate: output -->
```text
'@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585'
```

Now run the same dry runs again. The first is the privileged hostPath Pod. The
second is a Pod with the builder's own shape from step 4:

```bash
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml 2>&1 | cut -c1-400
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f probe-esc.yaml 2>&1 | grep -v '^Warning'
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "baseline:latest": host namespaces (hostNetwork=true), hostPath volumes (volume "host"), privileged (container "c" must not set securityContext.privileged=true)
Error from server (Forbidden): error when creating "evil.yaml": pods "evil" is forbidden: ValidatingAdmissionPolicy 'p07-09-agent-pods' with binding 'p07-09-agent-pods' denied request: agent Pods may not use the host network
```

<!-- gate: output -->
```text
pod/probe-esc created (server dry run)
check: the policy refuses the privileged hostPath Pod: ok
```

The same identity is now refused. The first line is still the Pod Security
warning, because the namespace still runs at `privileged`. The second line is
the refusal. It names the policy, the binding and the rule that failed: "agent
Pods may not use the host network". The Pod breaks other rules too, and the
message names only the first one that failed. The builder's own shape passes,
so the rules narrow the namespace without breaking the build.

##### The probes

One refusal does not show that the other 22 rules work, or that the policy
admits what it should. A CEL expression can be wrong in ways that one example
never shows, and `failurePolicy: Fail` turns an error into a refusal, so a
broken rule can look like a working one. The lab therefore tests the policy
with a battery of probes. First it creates two real Pods that meet every rule,
as the controller's identity, so that the ephemeral container and update
probes have a running Pod to act on. `target2` has its seccomp profile and
`runAsNonRoot` on its container only, and not on the Pod.

```bash
kubectl create --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f target.json
kubectl create --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f target2.json
kubectl -n p07-09-builds wait --for=condition=Ready pod/target pod/target2 --timeout=150s
```

<!-- gate: output -->
```text
pod/target created
# ...
pod/target2 created
# ...
pod/target condition met
pod/target2 condition met
```

Each probe is one request, and the table records its name, what the lab
expected and what it observed. A Pod is a server dry run, created with the
controller's identity, so the answer is the one that the controller's
ServiceAccount would get, and nothing is created. A patch of the
`ephemeralcontainers` subresource, an update and a namespace label are server
dry runs made as the cluster admin, because RBAC for those is not what the
table tests, and the policy does not look at who asks. The lab builds each Pod
with a `jq` filter on a base Pod, and the `eph_json` function builds each
ephemeral container. Both are in [`labs/07-09.sh`][r3].

```bash
# a Pod: a server dry run as the controller's identity
kubectl create --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f -
# an ephemeral container: a patch of the subresource, as the cluster admin
kubectl -n p07-09-builds patch pod target --subresource=ephemeralcontainers --dry-run=server -p "$(eph_json "$FILTER")"
# an update and a namespace label, as the cluster admin
kubectl -n p07-09-builds label pod target probe=update --dry-run=server
kubectl label ns p07-09-old probe=1 --dry-run=server
```

A denial has to carry the message of the rule that the probe tests. A probe
that an earlier rule refused counts as a miss, so a probe cannot pass for the
wrong reason. The table cuts each observed message at 72 characters. The lab's
103 probes are in the transcript ([`evidence/07-09.txt`][r4]), and the groups
below quote one or a few from each. The first group is what the policy must
admit.

<!-- gate: output -->
```text
# A denial must carry the message of the rule it tests, or the probe counts as a miss.
name                            expected  observed
# the shapes the policy must admit
plain-restricted                admitted  admitted
# ...
agent-pod-of-build-1            admitted  admitted
# ...
builder-mirrored-host           admitted  admitted
# ...
ephemeral-inherits-pod          admitted  admitted
ephemeral-container-only        admitted  admitted
update-label-on-running-pod     admitted  admitted
```

`agent-pod-of-build-1` is the agent Pod that build 1 ran as. The lab captured
the Pod of build 1 as the API server stored it and sent it to the policy again
as a server dry run, and the policy admitted it. That copy is a capture, not a
reconstruction. `builder-mirrored-host` gives the builder a made-up registry
host and repository path, with the same tag and the pinned digest, and it is
admitted, because only the digest is compared. No probe varies the tag, and the
policy never reads it. It is a dry run with a host that does not exist,
not a run through a real mirror. `ephemeral-inherits-pod` adds a debug
container that leaves out its own seccomp profile and `runAsNonRoot` to
`target`, whose Pod sets both, and it is admitted, because the effective
setting is the container's own or else the Pod's. `ephemeral-container-only`
adds a debug container that sets its own seccomp profile and `runAsNonRoot` to
`target2`, whose Pod sets neither, and it is admitted too. A label change on a
running Pod is admitted as well.

The second group is the impostors, Pods that copy one part of the builder. A
container named `buildkit` that carries one builder property, such as
`Unconfined` seccomp, but runs another image, is refused. So is the whole
builder shape with another digest, or with a tag and no digest. So is the
pinned image under another name, and so is the pinned image in an init
container. Each probe changes one thing, so the message names the rule of the
property that the impostor copied.

<!-- gate: output -->
```text
# the lab's own evil Pod, and the old name-based exceptions
evil-from-the-lab               denied    denied: agent Pods may not use the host network
impostor-name-seccomp           denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
impostor-name-apparmor          denied    denied: AppArmor may not be Unconfined, the pinned builder excepted
impostor-name-caps              denied    denied: no capability may be added, the pinned builder excepted
impostor-name-escalation        denied    denied: allowPrivilegeEscalation must be false, the pinned builder excep
# ...
impostor-other-digest           denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
impostor-tag-without-digest     denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
# ...
pinned-image-in-init            denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
```

The third group is the Pod-level fields, and the fourth is the container
level. Each denial carries its own rule's message. The three HostProcess
probes set the field at both levels, at container level only and at Pod level
only, and the rule refuses each. A host in a liveness, startup or readiness
probe, or in a lifecycle hook, is refused.

<!-- gate: output -->
```text
# Pod-level fields
podlevel-seccomp-unconfined     denied    denied: the Pod-level seccomp profile may not be Unconfined
# ...
hostnetwork                     denied    denied: agent Pods may not use the host network
# ...
hostpath-volume                 denied    denied: agent Pods may not mount host paths
# ...
selinux-custom-type             denied    denied: SELinux: only the standard container types, and no user or role
# ...
podlevel-runasuser-0            denied    denied: no container may run as user 0
podlevel-no-runasnonroot        denied    denied: every container needs runAsNonRoot true, its own or the Pod's
```

<!-- gate: output -->
```text
# container-level fields
hostport                        denied    denied: agent containers may not use host ports
# ...
procmount-unmasked              denied    denied: agent containers may not unmask /proc
plain-privileged                denied    denied: agent containers may not be privileged
# ...
plain-escalation-unset          denied    denied: allowPrivilegeEscalation must be false, the pinned builder excep
# ...
windows-hostprocess             denied    denied: agent containers may not be HostProcess containers
hostprocess-container-only      denied    denied: agent containers may not be HostProcess containers
hostprocess-pod-only            denied    denied: agent containers may not be HostProcess containers
# ...
liveness-probe-host             denied    denied: agent containers may not set a host in a probe or a lifecycle ho
# ...
init-sidecar-readiness-host     denied    denied: agent containers may not set a host in a probe or a lifecycle ho
```

The builder may do less than its name suggests. Adding a capability other than
SETUID and SETGID, running privileged, running as root, not dropping ALL and
sharing the host's PID namespace are all refused for the pinned builder
itself, and so is a sidecar with `Unconfined` seccomp next to the builder.

<!-- gate: output -->
```text
# the builder may do less than its name suggests
builder-add-chown               denied    denied: the pinned builder may add only SETUID and SETGID
builder-add-sys-admin           denied    denied: the pinned builder may add only SETUID and SETGID
# ...
builder-no-runasnonroot         denied    denied: every container needs runAsNonRoot true, its own or the Pod's
builder-not-dropping-all        denied    denied: agent containers must drop ALL capabilities
# ...
builder-plus-plain-sidecar      denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
```

Init and ephemeral containers follow the same rules as the others, and an
ephemeral container named `buildkit` with the pinned image is not the builder,
so it is refused. The last pair shows that the policy reads the effective
setting. In the first, the patch leaves out the seccomp profile and
`runAsNonRoot` of the debug container, and in the second only `runAsNonRoot`.
On `target`, whose Pod sets both, that kind of omission was admitted
(`ephemeral-inherits-pod`). On `target2`, whose Pod sets neither, the first is
refused for seccomp and the second for `runAsNonRoot`.

<!-- gate: output -->
```text
# init containers and ephemeral containers (patched as the cluster admin: the policy does not look at who asks)
init-privileged                 denied    denied: agent containers may not be privileged
ephemeral-privileged            denied    denied: agent containers may not be privileged
# ...
ephemeral-named-buildkit        denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
# ...
ephemeral-no-seccomp-c          denied    denied: seccomp must be RuntimeDefault or Localhost, the pinned builder 
ephemeral-no-nonroot-c          denied    denied: every container needs runAsNonRoot true, its own or the Pod's
```

The dry runs of a patch print `patched` and not a dry-run suffix, so the lab
also checks that no probe left an ephemeral container behind.

<!-- gate: output -->
```text
check: the ephemeral container probes left no ephemeral container on the Pods: ok
```

A Pod that predates the policy is not touched by it. The policy acts on new
and updated Pods only. `legacy` was created before the policy, with `hostPID`.
It cannot be updated, even by a label, while it breaks a rule, but it can be
deleted. Pod Security treats this differently: it exempts updates that change
only metadata. So a violator that predates the policy stays until someone
removes it.

<!-- gate: output -->
```text
# a Pod that predates the policy
update-label-on-old-violator    denied    denied: agent Pods may not use the host PID namespace
delete-of-old-violator          admitted  admitted
```

The namespace policy is probed as well. A namespace with no level, and a
relabel of the builds namespace, are admitted. A namespace with no level is
admitted because the policy reads only an explicit `privileged` label, and
what such a namespace is held to depends on the cluster's Pod Security
default, as the paragraph before the policy says. A namespace that is already
`privileged` may still be updated. Creating a namespace as `privileged`, or
labelling another namespace so, is refused.

<!-- gate: output -->
```text
ns-create-unlabelled            admitted  admitted
ns-relabel-builds               admitted  admitted
ns-update-old-privileged        admitted  admitted
# ...
ns-create-privileged            denied    denied: only p07-09-builds may be labelled enforce=privileged
ns-label-other-privileged       denied    denied: only p07-09-builds may be labelled enforce=privileged
```

A binding that selects a namespace by name only holds if the name label cannot
be forged. The lab tries to give `p07-09-other` the name of the builds
namespace:

```bash
kubectl label ns p07-09-other kubernetes.io/metadata.name=p07-09-builds --overwrite
kubectl get ns p07-09-other -o jsonpath='{.metadata.labels.kubernetes\.io/metadata\.name}{"\n"}'
```

<!-- gate: output -->
```text
namespace/p07-09-other labeled
# ...
p07-09-other
# ...
check: the namespace name label is still the namespace's own: ok
```

The API server accepts the command and keeps the namespace's own name, so the
binding by name holds. The lab ends the battery with its count and a check
that every probe matched, message included:

<!-- gate: output -->
```text
probes: 103; matched, message included: 103
check: every probe matched its expectation (misses: none): ok
```

##### A second build under the policy

The lab deletes the probe Pods, then triggers build 2. Its agent Pod is
created with the policy in force. The Jenkinsfile is the same, and so is the
cluster.

```bash
kubectl -n p07-09-builds delete pod legacy target target2 --now --wait=true
```

<!-- gate: output -->
```text
pod "legacy" deleted from p07-09-builds namespace
pod "target" deleted from p07-09-builds namespace
pod "target2" deleted from p07-09-builds namespace
```

<!-- gate: output -->
```text
trigger: HTTP 201
# ...
t=0s agent Pods in p07-09-builds: catalog-ci-2-czkmp-l9bt5-15spn Running
build 2 finished: SUCCESS after 92 seconds
```

The build ran with the policy in force and finished with SUCCESS after 92
seconds. The console shows the same stages as build 1, and the registry agrees
with the build on build 2's own digest:

```bash
grep -E 'checked out|ok[[:space:]]+github|built: sha256|registry says|Finished:' console2.txt | cut -c1-150
```

<!-- gate: output -->
```text
+ git log -1 --format=checked out %h
checked out 9785fb0
ok      github.com/bookstore/catalog    0.006s  coverage: 6.2% of statements
+ echo 'built: sha256:6e287a59b358dac01aed8767584d8b49360b54edd175c9494fb4bf621d01f0ad'
built: sha256:6e287a59b358dac01aed8767584d8b49360b54edd175c9494fb4bf621d01f0ad
registry says: sha256:6e287a59b358dac01aed8767584d8b49360b54edd175c9494fb4bf621d01f0ad
Finished: SUCCESS
```

The lab then reads the agent Pod of build 2 as the API server stored it, with
the fields that the policy reads. The builder keeps its two `Unconfined`
profiles, escalation and the two capabilities, and the other containers carry
the restricted shape that the Jenkins plugin fills in:

```bash
jq -r 'def v(x; d): x | if . == null then d else . end; "Pod: hostNetwork=\(v(.spec.hostNetwork; false)) hostPID=\(v(.spec.hostPID; false)) hostIPC=\(v(.spec.hostIPC; false)) seccomp=\(v(.spec.securityContext.seccompProfile.type; "unset")) runAsNonRoot=\(v(.spec.securityContext.runAsNonRoot; "unset")) hostPath volumes=\([.spec.volumes[]? | select(.hostPath)] | length)", (.spec.containers[] | "\(.name): image=\(.image | split("@")[1][0:19])... seccomp=\(v(.securityContext.seccompProfile.type; "Pod")) apparmor=\(v(.securityContext.appArmorProfile.type; "none")) escalation=\(v(.securityContext.allowPrivilegeEscalation; "unset")) runAsNonRoot=\(v(.securityContext.runAsNonRoot; "Pod")) drop=\(v(.securityContext.capabilities.drop; []) | join(",")) add=\(v(.securityContext.capabilities.add; []) | join(",") | if . == "" then "none" else . end)")' agent-2.json
```

<!-- gate: output -->
```text
Pod: hostNetwork=false hostPID=false hostIPC=false seccomp=RuntimeDefault runAsNonRoot=true hostPath volumes=0
jnlp: image=sha256:347facce94e4... seccomp=RuntimeDefault apparmor=none escalation=false runAsNonRoot=true drop=ALL add=none
go: image=sha256:e48d0fb2a2d1... seccomp=RuntimeDefault apparmor=none escalation=false runAsNonRoot=true drop=ALL add=none
buildkit: image=sha256:0d706fe3ed56... seccomp=Unconfined apparmor=Unconfined escalation=true runAsNonRoot=true drop=ALL add=SETUID,SETGID
```

`jnlp` and `go` have escalation false, the `RuntimeDefault` profile and no
added capability. `buildkit` has `Unconfined` seccomp and AppArmor, escalation
true, and SETUID and SETGID. This is the real agent Pod, and the policy
admitted it. The lab also checks that the Pod is newer than the binding, so
that the policy was in force when it was created, and that build 2 succeeded:

<!-- gate: output -->
```text
agent Pod of build 2 created: 2026-12-22T11:21:06Z; policy binding created: 2026-12-22T11:20:38Z
check: build 2 succeeded: ok
check: the agent Pod of build 2 was created after the policy: ok
```

The builds namespace holds no Pods afterwards, and the registry now has the
tags of both builds:

```bash
kubectl -n p07-09-builds get pods
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/bookstore/catalog/tags/list
```

<!-- gate: output -->
```text
No resources found in p07-09-builds namespace.
# ...
{"name":"bookstore/catalog","tags":["b1","b2"]}
```

##### What the policy does not stop

The policy narrows the namespace. It does not make it safe, and its limits
matter.

**The exception is for the pinned image, not for BuildKit's command.** Anyone
who may create a Pod in this namespace, and anyone who writes a Jenkinsfile
that runs in the agent's containers, can run any command in the pinned builder
container, with `Unconfined` seccomp and AppArmor, SETUID, SETGID and
`allowPrivilegeEscalation` true, inside the rootless user namespace. The probe
`limit-builder-command` shows it: the pinned image with the command `sh -c
"id; sleep 1"` is admitted. The Jenkinsfile itself starts the builder as
`sleep 86400` and runs its shell steps inside it with exec. Exec is not Pod
admission, so no admission policy sees it.

**Some fields are not checked at all.** The five `limit-` probes record that
a command, a node name, a priority class, a `runAsGroup` of 0 and the audience
of a projected ServiceAccount token are admitted. The args, the environment
and the name of the ServiceAccount are unchecked as well, because no rule
reads them. That comes from reading the policy and is not a probe. The list is
a set of examples, and not the whole of what is open: anything the rules above
do not name is unchecked. That includes the image of every container other
than the builder, which may come from any registry, with any tag or none,
volumes other than `hostPath`, `shareProcessNamespace`,
`automountServiceAccountToken`, `hostAliases`, `fsGroup` and
`supplementalGroups`. The lab keeps the five probes as a list of what is open.

<!-- gate: output -->
```text
# what the policy does not look at: the pinned image with any command, a node name, a priority class, group 0, any token audience
limit-builder-command           admitted  admitted
limit-nodename                  admitted  admitted
limit-priority-class            admitted  admitted
limit-group-0                   admitted  admitted
limit-projected-token           admitted  admitted
```

**The policy is a CEL copy of baseline, so it drifts when the standard
changes.** The namespace keeps its `baseline` warn and audit labels, so Pod
Security still prints what it thinks of each Pod, and a difference between
that and the policy is how drift shows. Some differences are known. The sysctl
list carries two entries that were added in Kubernetes 1.37, so an older
cluster would admit two sysctls that its own Pod Security refuses. The
`hostCgroupNamespace` field is behind a feature gate in 1.38 and absent from
1.37. The policy does not relax
`runAsNonRoot`, `runAsUser` or `procMount` for a Pod with `hostUsers: false`,
as Pod Security does, so it is stricter there. It has no list of allowed
volume types beyond the refusal of `hostPath`, so it admits volume types that
`restricted` would not.

**It acts on new and updated Pods only.** A violator that predates it stays,
and cannot be updated while it breaks a rule, but it can be deleted, as the
probes above showed. For an old violator, delete it, and expect anything that
patches the Pod, such as a finalizer or a label, to be refused until it is gone;
this follows from the policy and the recorded refusal, and no probe tried a
finalizer. Pod Security instead exempts updates that change only
metadata. Apply the policy before the first build in a real namespace. This
lab applies it after build 1 so that it can show the namespace before and
after. A few seconds pass between the creation of a policy and its first
refusal, so the lab waits for the first refusal before it trusts the policy.

**Only probes prove its behaviour.** The policy uses `failurePolicy: Fail`, so
an expression that raises an error refuses the Pod. An error is
indistinguishable from a rule that works. The `status.typeChecking` field of
the policy stayed empty even for an expression that read a field that does not
exist, in a trial on Kubernetes 1.37.0 that is not part of the recorded lab,
so an empty status is no proof that the expressions are right.

**Who can leave the guard.** Anyone who can create or patch namespaces could
label one `privileged` outside the reach of the first binding, and anyone who
can delete a policy or a binding removes the guard. Keep those verbs with
cluster-admin, and do not give them to the controller's ServiceAccount. The
Role that step 7 showed for the controller is the namespaced
`j-jenkins-schedule-agents`, which cannot grant a cluster-scoped verb, but the
lab did not run `can-i` for namespaces, policies or bindings, so it does not
show that the controller lacks them. The namespace policy refuses the
`privileged` label on every namespace but the builds one. It does not cover a
namespace with no `enforce` label, which takes the cluster's Pod Security
default, as explained where the policy is introduced. The relabel probe above
shows that the name label the first binding relies on
cannot be forged. Before you adopt the namespace policy on a cluster, look for
namespaces that are already `privileged`, such as `kube-system` or a
distribution's own. The policy still lets those be updated, but a new
namespace that needs the level has to be added to the policy's expression
first.

**The real boundary is outside the policy.** Keep one namespace for each level
of trust, and let only the controller's ServiceAccount create Pods in it. The
lab grants that right to the controller and the policy does not enforce it.
User namespaces (`hostUsers: false`) are a further layer to evaluate, and not a
settled part of the boundary here. [05.02][ch0502un]
lists what they need and records a `hostUsers: false` Pod that failed to start
on kind, with a `sysfs` mount error. This chapter did not try the field on the
agent Pods. Step 4 already showed the rootless builder mapping its own user
namespace. The policy states the limit and does not claim to close it.

The step is deliberate because it shows a gap that the pipeline does not close
by itself. A Jenkins controller that can create Pods is a target. Chapter
[18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md) covers how an
attacker reaches a pipeline, and
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md)
covers how runners and their repositories are governed.

#### Step 12: Jenkins operations in brief

Three operations matter for a Jenkins that runs builds on Kubernetes.

The first is plugin pinning. Jenkins plugins update on their own schedule, and
a plugin update can change how a build behaves. The "pinned plugins" feature
that once held a plugin at a version was removed in Jenkins 2.0. Instead the
chart lists the plugins it installs under `controller.installPlugins`, with a
version on each, and the lab's controller came up with 72 plugins from five
pins. Pin the plugins you use, commit the resolved list, and upgrade the chart
and the pins together, so a chart upgrade cannot move a plugin without a
review. The [plugin management
page](https://www.jenkins.io/doc/book/managing/plugins/) describes how bundled
plugins are handled.

The second is the backup. Jenkins keeps its state in `$JENKINS_HOME`: the
jobs, the configuration and the secrets. The lab archived `config.xml`, `jobs`
and `secrets` from the controller's home, and then listed the archive. It
holds the job's `config.xml`, the job's first build record, and the two files
that decrypt the credentials. The archive is 47959 bytes.

```bash
kubectl -n p07-09-jenkins exec j-jenkins-0 -c jenkins -- tar -czf - -C /var/jenkins_home config.xml jobs secrets > jenkins-home.tgz
ls -l jenkins-home.tgz | awk '{print "backup bytes: " $5}'
```

<!-- gate: output -->
```text
backup bytes: 47959
```

```bash
tar -tzf jenkins-home.tgz | grep -E '^(config.xml|jobs/catalog-ci/(config.xml|builds/1/build.xml)|secrets/(master.key|hudson.util.Secret))$'
```

<!-- gate: output -->
```text
config.xml
jobs/catalog-ci/builds/1/build.xml
jobs/catalog-ci/config.xml
secrets/hudson.util.Secret
secrets/master.key
```

<!-- gate: output -->
```text
check: the backup holds the job, its first build and the key files: ok
```

Two files in `secrets/` decrypt the credentials: `master.key` and
`hudson.util.Secret`. A backup that holds them holds every credential Jenkins
stores. Keep those two files apart from the rest of the archive, with their
own access rules, as the [backup
guide](https://www.jenkins.io/doc/book/system-administration/backing-up/)
describes. The restore was not run in the lab. Its steps are the reverse of
the backup, and they have not been checked here.

The third is the controller itself. It holds the credentials, the jobs and the
right to create agent Pods. A compromised controller is a compromised
pipeline, so it belongs in the threat model, with the Pod that builds the
image and the registry it pushes to. Chapters
[18.08](../18-devsecops-practice/08-the-pipeline-as-a-target.md) and
[18.09](../18-devsecops-practice/09-runners-and-repository-governance.md)
treat that threat in full.

#### Credentials, and why OIDC is better where the target supports it

The registry credential in this lab is a username and password in a Kubernetes
Secret named `registry-push`. The Secret is mounted into the one Pod that
declares it, the agent. The controller cannot read it. Step 7 showed the
controller's `get secrets` answer as no in the builds namespace, and the same
check for the agent is no as well.

That protection has a limit, and the limit is in the namespace, not the job. A
Kubernetes Secret is scoped by namespace. Any Jenkinsfile that runs in the
builds namespace can declare a `secretKeyRef` to `registry-push`, and the
agent Pod it creates will get the value. So who can edit Jenkinsfiles, and how
many teams share one namespace, decide who can read the credential. In this
lab one team owns the one namespace, which is why the Secret is safe here. A
second team in the same namespace could read it from its own job.

A better design avoids the stored credential. A CI job asks its identity
provider for a short-lived token, the cloud or registry accepts the token, and
the token expires when the job ends. GitLab CI has a keyword for this,
`id_tokens`, which mints OIDC tokens for third-party services. The [GitLab
CI/CD YAML reference](https://docs.gitlab.com/ci/yaml/) documents it. The
cloud side of that design is in
[10.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md). This lab did
not run OIDC. Its registry takes a password, so the token flow was not
exercised here. Use OIDC where the target accepts it, and keep the Secret
design for the targets that do not.

### Part B: the pipeline in GitLab CI, run with gitlab-ci-local

Part B writes part of the [07.03](03-cicd-pipeline.md) pipeline as a
`.gitlab-ci.yml` and runs it with [gitlab-ci-local][g-readme], which runs a
GitLab CI file on one machine without a GitLab server. The README says it
runs jobs as a shell executor or a Docker executor. This part uses the Docker
executor, so each job is a container on the machine's Docker engine. Part C
runs the same file on a real GitLab server, with a runner whose jobs are Pods.

The file carries over three of 07.03's twelve jobs and adds two that 07.03
does not have. It leaves nine out, and a pass here does not say those gates
would pass:

| 07.03 job | In `.gitlab-ci.yml` | What changed |
|---|---|---|
| `build-test`: `go build`, `go vet`, `go test` | `vet`, `unit`, `build` | Three jobs, so each has its own `needs` |
| `secrets`: Gitleaks and TruffleHog over every commit | `secrets` | Gitleaks only; `GIT_DEPTH: "0"` fetches the history |
| `image-lint`: hadolint, an image build, Dockle | `dockerfile-lint` | hadolint only; the image build is Part A's |
| `sast`, `sca`, `image-scan`, `sbom`, `sign`, `manifests`, `policy`, `workflow-hardening`, `dast` | none | Not translated, and this file does not run them |
| none | `smoke`, `deploy-staging` | New: a service container, and a manual job with an environment |

The machine that runs Part B needs Docker, and the script refuses a remote
engine: it stops when `DOCKER_HOST` is set to anything other than a local unix
socket, or the Docker context points at another host. The gitlab-ci-local README does not mention `DOCKER_HOST` or a
remote engine, so the lab does not test one.

#### Step 13: the download and its checksum

The script downloads the release tarball for the host's operating system and
architecture. It then compares the tarball's SHA-256 with two values: a pin
written in the script, and the digest that GitHub publishes for the release
asset. It unpacks the tarball only when both match. The two commands below
are the core of that step, without the script's retries.

```bash
curl -fsSL -o "gcl-dl/$GCL_FILE" "https://github.com/firecow/gitlab-ci-local/releases/download/$GCL_V/$GCL_FILE"
curl -fsSL "https://api.github.com/repos/firecow/gitlab-ci-local/releases/tags/$GCL_V" | jq -r --arg n "$GCL_FILE" '.assets[]|select(.name==$n)|.digest' | sed 's/^sha256://'
```

<!-- gate: output -->
```
gitlab-ci-local-linux-amd64.tar.gz: sha256 ed61487afc8ff7a4... matches the pin and the published digest
```

Version 4.79.1 was released on 2026-12-20 ([release page][g-rel]). The pin
for the Linux amd64 tarball is
`sha256:ed61487afc8ff7a4dd1402e9c8fb1735295ae15018404cd89619120cf9188fa2`.
The script carries pins for the other three platforms it supports. A mismatch
removes the file and stops Part B.

#### Step 14: reading the file

The file is two parts. `gitlab-ci.yml` holds the jobs, and `templates.yml`
holds a hidden job that several of them reuse. Images are pinned by digest,
with the tag in a comment, as the guide's baseline asks.

```yaml
# .gitlab-ci.yml for the Bookstore catalog service (07.09): 07.03's build-test,
# secrets and image-lint stages translated from GitHub Actions. It runs with
# gitlab-ci-local on a laptop (Docker executor) and on a GitLab Runner with the
# Kubernetes executor. Images are pinned by digest, the tag in a comment.
include:
  - local: ci/templates.yml

stages: [verify, test, build, deploy]

# The runner's job Pods have a read-only root filesystem; /tmp is the writable
# emptyDir, so every job uses it as HOME.
variables:
  HOME: /tmp

workflow:
  rules:
    - if: $CI_PIPELINE_SOURCE == "merge_request_event"
    - if: $CI_COMMIT_BRANCH

dockerfile-lint:
  stage: verify
  image:
    name: ghcr.io/hadolint/hadolint@sha256:a1d49ae1a4e83c1dbad26b8c1ad7588c8bd1e04f4866b34ad3cac50335198552 # v2.15.1-alpine
    entrypoint: [""]
  needs: []
  script:
    - hadolint --failure-threshold warning Dockerfile

secrets:
  stage: verify
  image:
    name: ghcr.io/gitleaks/gitleaks@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f # v8.30.1
    entrypoint: [""]
  needs: []
  variables:
    GIT_DEPTH: "0"
  script:
    - gitleaks git --no-banner --redact .

vet:
  extends: .go
  stage: verify
  needs: []
  script:
    - go vet ./...

unit:
  extends: .go
  stage: test
  needs: [vet]
  script:
    - go test -count=1 -cover ./... | tee coverage.txt
  coverage: '/coverage: \d+(?:\.\d+)?% of statements/'
  artifacts:
    paths: [coverage.txt]
    expire_in: 1 day

build:
  extends: .go
  stage: build
  needs: [unit]
  script:
    - mkdir -p dist
    - go build -trimpath -ldflags="-s -w" -o dist/catalog .
    - sha256sum dist/catalog | tee dist/catalog.sha256
  artifacts:
    paths: [dist/]
    expire_in: 1 day

smoke:
  stage: build
  image: alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
  services:
    - name: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 # 1.37
      alias: web
      command: ["sh", "-c", "echo from-the-service >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
  needs:
    - job: build
      artifacts: true
  script:
    - ls -l dist
    - sha256sum -c dist/catalog.sha256
    - sleep 2
    - wget -qO- -T 5 http://web:8080/

deploy-staging:
  stage: deploy
  image: alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
  needs: [smoke]
  environment:
    name: staging
  rules:
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
      when: manual
      allow_failure: true
  script:
    - echo "would roll $CI_COMMIT_SHORT_SHA out to $CI_ENVIRONMENT_NAME"
```

```yaml
# Shared pieces for the catalog pipeline (07.09), pulled in with `include:`.
# A job whose name starts with a dot is a template: it never runs by itself.
.go:
  image: golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674
  variables:
    GOCACHE: /tmp/go-cache
    GOMODCACHE: /tmp/go-mod
    GOFLAGS: -buildvcs=false
    CGO_ENABLED: "0"
```

Both files are under
[`examples/bookstore/ci/gitlab/`][g-dir]. Seven keywords carry the design.

- `include: local:` pulls `ci/templates.yml` into the file. The README says
  that includes from external sources are fetched once and cached, and that
  `--fetch-includes` refreshes them. Only a local include ran in the lab.
- A job whose name starts with a dot is a hidden job and never runs by
  itself. `.go` holds the image, the cache paths and `CGO_ENABLED`, and
  `extends: .go` copies them into `vet`, `unit` and `build`.
  `HOME: /tmp` is set for every job because the runner's job Pods in Part C
  have a read-only root filesystem, and `/tmp` is the writable path.
- `stages` sets an order, and `needs` overrides it. A job with `needs` starts
  when the jobs it names finish, not when its stage starts. An empty list,
  `needs: []`, starts the job as soon as the pipeline is created.
  `dockerfile-lint`, `secrets` and `vet` all have it, so none of them waits
  for another. `unit` needs `vet`, and `build` needs `unit`.
- `smoke` lists `build` under `needs` with `artifacts: true`. A job that uses
  `needs` no longer downloads the artifacts of every earlier stage, and it
  can take artifacts only from the jobs in its `needs` list. `true` is the
  default, and the file writes it out to show the choice: `artifacts: false`
  would order the two jobs and download nothing.
- `artifacts` keeps `dist/` from `build` and `coverage.txt` from `unit`, each
  for one day. `coverage` is a regular expression that GitLab reads from the
  job log. The pattern here matches the line that `go test -cover` prints.
- `services` starts a second container next to the job's container and makes
  it reachable by its `alias`, here `web`. The service is a pinned busybox
  that serves one file, and `smoke` fetches it with `wget`. In Part C the
  same keyword becomes a third container in the job Pod.
- `rules` and `environment` define `deploy-staging`. The rule matches only on
  the default branch and makes the job manual. The GitLab documentation says
  that `allow_failure` defaults to `false` for a job added with
  `rules:when: manual`, the opposite of a job added with `when: manual`, so
  the file sets `allow_failure: true` to get the usual manual job.
  `environment: name: staging` names the environment, and `workflow:rules`
  at the top decides when a pipeline is created at all.

The `--list` command prints what gitlab-ci-local read from the two files,
without running anything:

```bash
gitlab-ci-local --version
(cd pipeline && gitlab-ci-local --list 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')
```

<!-- gate: output -->
```
4.79.1
```

<!-- gate: output -->
```
parsing and downloads finished in 76 ms.
json schema validated in 270 ms
name             description  stage   when        allow_failure  environment  needs
dockerfile-lint               verify  on_success  false                       []
secrets                       verify  on_success  false                       []
vet                           verify  on_success  false                       []
unit                          test    on_success  false                       [vet]
build                         build   on_success  false                       [unit]
smoke                         build   on_success  false                       [build]
deploy-staging                deploy  manual      true           staging      [smoke]
```

The seven jobs and their `needs` come out as written. `deploy-staging` shows
`manual`, `allow_failure` true and the `staging` environment. Three jobs show
`[]`, which is the three that start at once.

#### Step 15: running it

The script runs the whole pipeline with two jobs at a time and the
`CI_DEFAULT_BRANCH` variable set to `main`. gitlab-ci-local reads the default
branch from the repository's remote, and the lab's repository has a fake one
that the script points at `main`. The variable makes the rule on
`deploy-staging` match.

```bash
(cd pipeline && gitlab-ci-local --concurrency 2 --variable CI_DEFAULT_BRANCH=main) > gcl-run.txt 2>&1
grep -E 'starting|finished|PASS|FAIL|coverage:|catalog: OK|no leaks' gcl-run.txt | cut -c1-160 | head -40
```

<!-- gate: output -->
```
gitlab-ci-local exit code 0 after 117 seconds
```

<!-- gate: output -->
```
parsing and downloads finished in 69 ms.
secrets         starting ghcr.io/gitleaks/gitleaks@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f (verify)
dockerfile-lint starting ghcr.io/hadolint/hadolint@sha256:a1d49ae1a4e83c1dbad26b8c1ad7588c8bd1e04f4866b34ad3cac50335198552 (verify)
secrets         > 11:23AM INF no leaks found
dockerfile-lint finished in 6.25 s
secrets         finished in 6.28 s
vet             starting golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 (verify)
vet             finished in 37 s
unit            starting golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 (test)
unit            > ok    github.com/bookstore/catalog    0.007s  coverage: 6.2% of statements
unit            finished in 35 s
build           starting golang:1.26.12-alpine@sha256:e48d0fb2a2d1aa6959b08cc4424ac6ec0f166af3812b6beec13b56dfc401c674 (build)
build           finished in 29 s
smoke           starting alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 (build)
smoke           > dist/catalog: OK
smoke           finished in 5.91 s
 PASS  dockerfile-lint
 PASS  secrets        
 PASS  vet            
 PASS  unit            6.2% coverage
 PASS  build          
 PASS  smoke          
pipeline finished in 1.94 min
```

The exit code was 0 after 117 seconds, and the tool reported 1.94 minutes.
Six jobs ran and passed. The two scanners started together and finished
within a second of each other. `vet` also has `needs: []`, so it was ready at
the start, and it waited for a free slot, not for another job, because the
run allows two jobs at a time. `unit` ran next, then `build`, then `smoke`,
which checked the binary against the checksum that `build` wrote.
`deploy-staging` did not run, because a manual job waits to be started. The
coverage is 6.2 percent of statements, the same figure that the Jenkins build
printed in Part A, and the `coverage` pattern in the file matches the line
that `go test -cover` prints.

The `secrets` job read the lab repository's history, which is one commit, and
found no leaks. That says little about a real repository. Its value in the
lab is that the job ran and reached its tool.

#### Steps 16 and 17: artifacts, a manual job, and a trigger it cannot run

The Docker executor copies artifacts to and from `.gitlab-ci-local/artifacts`,
as the README says. Step 16 lists what the two jobs left there, then runs the
manual job by its name:

```bash
(cd pipeline && ls -1 .gitlab-ci-local/artifacts/build/dist .gitlab-ci-local/artifacts/unit 2>&1)
(cd pipeline && gitlab-ci-local --variable CI_DEFAULT_BRANCH=main deploy-staging 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | grep -E 'would roll|PASS|FAIL')
```

<!-- gate: output -->
```
.gitlab-ci-local/artifacts/build/dist:
catalog
catalog.sha256

.gitlab-ci-local/artifacts/unit:
coverage.txt
```

<!-- gate: output -->
```
deploy-staging $ echo "would roll $CI_COMMIT_SHORT_SHA out to $CI_ENVIRONMENT_NAME"
deploy-staging > would roll 1e98e008 out to staging
 PASS  deploy-staging
```

`build` left the binary and its checksum, and `unit` left the coverage file,
which are the paths its `artifacts` keyword names. The manual job ran when
asked for, and the environment name reached the script as
`CI_ENVIRONMENT_NAME`. The job echoes a line and deploys nothing. The short
commit hash in the output belongs to the lab's own throwaway repository.

Step 17 is a deliberate step. It writes a second file, `downstream.yml`, with
one job that uses `trigger:` to start a pipeline in another project, and asks
gitlab-ci-local to read it:

```yaml
stages: [deploy]
downstream:
  stage: deploy
  trigger:
    project: group/other-project
```

```bash
(cd pipeline && gitlab-ci-local --file downstream.yml --list 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')
```

<!-- gate: output -->
```
 WARN  The job: `downstream` will be no-op. Multi-project pipeline is not supported by gitlab-ci-local
parsing and downloads finished in 44 ms.
json schema validated in 274 ms
name        description  stage   when        allow_failure  environment  needs
downstream               deploy  on_success  false                     
```

The tool lists the job and warns that it will do nothing: "Multi-project
pipeline is not supported by gitlab-ci-local". The warning comes from
`src/parser-includes.ts` in the release ([source][g-src]). A pipeline that
leans on a multi-project trigger gets no check from this tool for that job.

Four limits follow. Three are stated as what the lab did not do, and one is
what the tool's source says it does not do.

- The README has no table of supported keywords. The lab ran the keywords in
  the file above and no others, so any other keyword is untested here.
- The 4.79.1 source names five things the tool skips, each with a warning.
  `trigger:` with `include:` and a `project` or a `template` is a no-op
  ([`job.ts`][g-job], lines 1833 and 1836). Functions in a `$[[ ... ]]`
  interpolation block are a no-op ([`parser.ts`][g-parser], line 440). A
  `needs:` entry with a `project` or a `pipeline` key is ignored
  ([`validator.ts`][g-validator], lines 61 and 65). A file that depends on any
  of them passes this tool without those parts being checked.
- There is no GitLab server in Part B. The `id_tokens` keyword, protected
  variables and the environment records of a real server were not run. This
  is not a claim about the tool: the README does not say what it does with
  them. Part C is the part with a server, and it runs the same file.
- The tool ran against a local Docker engine only. The script refuses a
  remote one.

### The same pipeline in three engines

The table sets 07.03's GitHub Actions workflow beside the GitLab file above
and an Azure Pipelines file that was not run. The GitHub column reads the
repository's own `bookstore-pipeline.yml`. The Azure column is cited from
Microsoft's pages, each read on 2026-12-21, and every cell carries the date
the page itself shows.

| Concept | GitHub Actions (07.03) | GitLab CI (run here) | Azure Pipelines (cited, not run) |
|---|---|---|---|
| Entry point | The reusable workflow has `on: workflow_call`; a caller chooses `pull_request` | `workflow: rules`, then the jobs | `trigger:` with a branch list |
| Grouping above a job | None: a workflow is a set of jobs | `stages: [verify, test, build, deploy]` | `stage:`; stages run in order unless `dependsOn` says otherwise (2026-11-02) |
| A unit of work | `jobs.<id>` with steps | A job with `script` | `job:` with `steps` (2026-11-02); a job id may hold only letters, digits and `_` |
| Dependency | `needs:` | `needs:`; `needs: []` starts at once | `dependsOn` on a stage or a job; `dependsOn: []` on a stage means no wait (2026-11-02) |
| Condition | `if:` | `rules:`, `workflow:rules` | `condition:`; setting one replaces the default `succeeded()` (2026-05-07) |
| Reuse | A reusable workflow called with `uses:` | `include:`, a hidden job and `extends:` | `template:` for stages, jobs and steps, with `parameters` (2026-06-22) |
| Environment and approval | The reusable workflow declares none | `environment:` and a manual rule; no approval run here | A `deployment` job with `environment:`; approvals are set on the environment, not in the YAML (2026-09-23, 2026-12-03) |
| Stored secret | `secrets.GITHUB_TOKEN` in the sign job | CI/CD variables | Secret variables in a variable group, or a service connection (2026-12-15) |
| Short-lived token | `id-token: write` on the sign job | `id_tokens` | Workload identity federation on an Azure Resource Manager service connection (2026-12-03) |

The Azure approvals row is the one with a consequence. The approvals page
says that approvals and other checks are not defined in the YAML file, so
users who change the pipeline file cannot change the checks before a stage.
Administrators of the resource manage them in the web interface. The files in
this chapter set no approval at all: the GitLab job is only marked manual, and
no protected environment was run here.

The variable group row has a related warning on its page. If a YAML pipeline
only names a variable group, anyone who can push code to the repository could
extract the secrets in it, so the pipeline must be authorised to use the
group. Pair the two rows when you review an Azure pipeline: the YAML says what
the job asks for, and the resource owner says what it may have.

#### `azure-pipelines.yml`, cited and not run

The file below is the same pipeline's shape in Azure's syntax. **It was not
run.** Running it needs an Azure DevOps organisation, which this chapter does
not create, and it is listed under [Cited, not run](#cited-not-run). Every
keyword is one that a Microsoft page names, the Go commands are copied from
the GitLab file, and the file uses only `script` and `bash` steps, so it
invents no task name. It leaves out the secret scan, the Dockerfile lint, the
service container and the artifact hand-off, because each needs a task, a
container resource or a step whose syntax this chapter did not read.

```yaml
# azure-pipelines.yml: cited, not run. Keywords from Microsoft Learn pages
# read on 2026-12-21; the page dates are in the list below the file.
trigger:
  - main

pool:
  vmImage: ubuntu-latest

stages:
  - stage: verify
    jobs:
      - job: vet
        steps:
          - template: templates/go-steps.yml
            parameters:
              command: go vet ./...
  - stage: test
    dependsOn: verify
    jobs:
      - job: unit
        steps:
          - template: templates/go-steps.yml
            parameters:
              command: go test -count=1 -cover ./...
  - stage: build
    dependsOn: test
    jobs:
      - job: build
        steps:
          - template: templates/go-steps.yml
            parameters:
              command: go build -trimpath -ldflags="-s -w" -o dist/catalog .
  - stage: deploy
    dependsOn: build
    condition: and(succeeded(), eq(variables['Build.SourceBranch'], 'refs/heads/main'))
    jobs:
      - deployment: deploy_staging
        environment: staging
        strategy:
          runOnce:
            deploy:
              steps:
                - bash: echo "would roll out to staging"
```

```yaml
# templates/go-steps.yml: a steps template with one parameter.
parameters:
  - name: command
    type: string
steps:
  - script: ${{ parameters.command }}
    displayName: ${{ parameters.command }}
```

What each construct rests on:

- `trigger`, `pool: vmImage`, and a `template:` step with `parameters`, with
  the template file declaring `parameters` and `steps`: the
  [templates page][az-tpl], updated 2026-06-22.
- `stages`, `stage`, `dependsOn` and `jobs`: the [stage schema][az-stage],
  updated 2026-11-02. Stages run in order by default, and the page's own
  example runs two jobs of one stage in parallel. In this file `dependsOn`
  repeats the default and is there to show where the edge would go.
  `secrets` and `dockerfile_lint` would be two more jobs in the `verify`
  stage, running beside `vet`.
- `job` and `steps`: the [job schema][az-job], updated 2026-11-02. The job id
  allows only letters, digits and underscores, which is why `deploy-staging`
  becomes `deploy_staging`.
- `deployment`, `environment` and `strategy: runOnce: deploy: steps`: the
  [deployment schema][az-dep], updated 2026-09-23. Its example comments that
  the environment is created if it does not exist. The page says that `deploy`
  is a keyword and cannot be the deployment's name.
- `condition` with `and(succeeded(), eq(variables['Build.SourceBranch'],
  'refs/heads/main'))`: the [conditions page][az-cond], updated 2026-05-07.
  The page says a `condition` overwrites the default one, which is why the
  expression restates `succeeded()`.
- The approval on `staging`: the [approvals page][az-appr], updated
  2026-12-03. It is configured on the environment in the web interface, so it
  is not in the file above. GitLab's manual job and Azure's approval are not
  the same control.

Azure's agent side differs from both. The [agents page][az-agents], updated
2026-11-18, says a Microsoft-hosted agent is a fresh virtual machine for each
job. A self-hosted agent runs on a machine you manage. The
[Docker agent page][az-docker], updated 2026-09-04, covers an agent container
that Kubernetes restarts after each job with `--once`, and says that
docker-based tasks do not work in a Pod on Kubernetes 1.19 and later. The
[KEDA scaler][keda] can scale an agent pool from its queue. None of this was
run here.

[g-readme]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/README.md
[g-rel]: https://github.com/firecow/gitlab-ci-local/releases/tag/4.79.1
[g-src]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/src/parser-includes.ts
[g-dir]: ../examples/bookstore/ci/gitlab/
[g-job]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/src/job.ts
[g-parser]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/src/parser.ts
[g-validator]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/src/validator.ts
[az-tpl]: https://learn.microsoft.com/en-us/azure/devops/pipelines/process/templates
[az-stage]: https://learn.microsoft.com/en-us/azure/devops/pipelines/yaml-schema/stages-stage
[az-job]: https://learn.microsoft.com/en-us/azure/devops/pipelines/yaml-schema/jobs-job
[az-dep]: https://learn.microsoft.com/en-us/azure/devops/pipelines/yaml-schema/jobs-deployment
[az-cond]: https://learn.microsoft.com/en-us/azure/devops/pipelines/process/conditions
[az-appr]: https://learn.microsoft.com/en-us/azure/devops/pipelines/process/approvals
[az-agents]: https://learn.microsoft.com/en-us/azure/devops/pipelines/agents/agents
[az-docker]: https://learn.microsoft.com/en-us/azure/devops/pipelines/agents/docker
[keda]: https://keda.sh/docs/2.19/scalers/azure-pipelines/

### Part C: GitLab CE and a runner on kind (runner evidence only)

**Runner, not reproducible on a small host.** This part needs more free
memory than most laptops and small servers have. The lab script refuses to
start when less than 7000 MiB is available. The run behind these numbers
started with 13844 MiB available. GitLab's [requirements page][ref-1] asks
for 8 vCPU and 16 GB for a single node, and gives 8 GB as the minimum in a
memory-constrained environment. The [memory-constrained settings
page][ref-2] lists a floor of 2 GB of RAM plus 1 GB of swap, with the
settings used below.

The numbers in this part come from one run on the runner VM: Ubuntu
26.04.1 LTS, 4 vCPU, about 16 GiB, kind v0.33.0 and Kubernetes v1.37.0.
The whole script took 502 seconds, far inside the 60-minute job limit.
Treat this part as a record of what one run measured. It is not a recipe a
small host can repeat, and the chapter does not cite it as one.

#### Part C, steps 1 and 2: GitLab CE as one container

Step 1 starts from the kind cluster built in
[chapter 00.07](../00-foundations/07-local-cluster-setup.md). Check that the
node is ready:

```bash
kubectl get nodes
```

<!-- gate: output -->
```
NAME                      STATUS   ROLES           AGE   VERSION
bookstore-control-plane   Ready    control-plane   37s   v1.37.0
```

Then read how much memory the host can still give before GitLab takes its
share. The script stops below 7000 MiB here.

<!-- gate: output -->
```
MemAvailable before: 13844 MiB
```

Step 2 runs GitLab CE 19.7.0 as one container. The image is pinned by
digest, the full reference is in the `docker run` command below, and it
sits on the kind Docker network at a fixed address. Pick that address
inside the kind network's subnet, which `docker network inspect kind` shows.
The script uses `GL_ADDR` for it below. The runner's `gitlabUrl` points at
the same address, so nothing in the lab depends on a name.

The lab serves GitLab over plain HTTP on that address. That keeps the lab
short. Do not carry these settings to a host that other people can reach.

The settings go in a file, one per line. The file is passed to the container
as `GITLAB_OMNIBUS_CONFIG`:

```text
external_url 'http://GITLAB_ADDRESS'
puma['worker_processes'] = 0
sidekiq['concurrency'] = 10
prometheus_monitoring['enable'] = false
gitlab_kas['enable'] = false
gitlab_rails['env'] = {'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000'}
gitaly['env'] = {'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000', 'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'}
gitlab_rails['initial_root_password'] = '<random>'
```

Each line does one thing. `puma['worker_processes'] = 0` runs Puma without
forked workers, and `sidekiq['concurrency'] = 10` caps the background job
threads. Prometheus is off, and so is the agent server (`gitlab_kas`). The
two `MALLOC_CONF` lines set allocator decay for Rails and Gitaly, and the
Gitaly variable caps how many command spawns run in parallel. The
[memory-constrained page][ref-2]
explains the rest. Replace `<random>` with a password you generate for the
run. The lab does not print it. The
[Docker install page][ref-3]
also describes where GitLab keeps an initial root password for 24 hours.

Start the container. The command is one line in the transcript; the line
breaks here are for the page:

```bash
docker run -d --name p07-09-gitlab --hostname gitlab.lab.test \
  --network kind --ip "$GL_ADDR" --shm-size 256m --memory 6g \
  --memory-swap 6g --env GITLAB_OMNIBUS_CONFIG="$(cat omnibus.txt)" \
  gitlab/gitlab-ce:19.7.0-ce.0@sha256:ee679d1bf127f7494bf39b8028193b4fab2dc71705856c19fc6f78ef94fc3716 | cut -c1-12
```

<!-- gate: output -->
```
644b850169f7
```

The image pull took 37 seconds. GitLab answered `/-/readiness` after 160
seconds. Check the memory the container holds at that point, and which
version it runs:

```bash
docker stats --no-stream --format 'gitlab container: {{.MemUsage}} ({{.MemPerc}} of its 6 GiB limit), {{.CPUPerc}} CPU' p07-09-gitlab
```

<!-- gate: output -->
```
gitlab container: 2.534GiB / 6GiB (42.24% of its 6 GiB limit), 38.51% CPU
```

```bash
docker exec p07-09-gitlab gitlab-rake gitlab:env:info 2>/dev/null | grep -E '^(GitLab information|Version|Revision|Database adapter)' | head -4
```

<!-- gate: output -->
```
GitLab information
Version:    19.7.0
Revision:   cbde02dd50b
Version:    14.63.0
```

The first `Version` line is GitLab's own, 19.7.0. The grep also caught the
version line of another part of the report, which is not GitLab's.

#### Part C, steps 3 and 4: the API token, the project, the runner, the chart

Step 3 makes the API usable. The lab creates a personal access token for
the root user with `gitlab-rails runner`, which is GitLab's documented way
to create one from the command line. The
[personal access token page][ref-4]
describes the calls. The token is not shown in the transcript and should not
appear in your terminal either. Keep it in a shell variable.

The examples below call the API through `glapi`, a small wrapper the lab
script defines. It sends the token from that variable with each request. It
is not part of this chapter's code, so write your own wrapper or call
`curl` directly with the same header.

Create a private project through the REST API:

```bash
glapi POST /projects -H 'Content-Type: application/json' --data @- <<<'{"name":"catalog","visibility":"private","initialize_with_readme":false,"default_branch":"main"}' | jq -c '{id, path_with_namespace, default_branch}'
```

<!-- gate: output -->
```
{"id":1,"path_with_namespace":"root/catalog","default_branch":"main"}
```

The project is id 1. Next, the runner. `POST /user/runners` creates a runner
linked to a user and returns its `glrt-` token once. The caller needs a token
with the `create_runner` scope. The
[users API page][ref-5]
has the request. The lab keeps the token in a variable and in a Kubernetes
Secret named `runner-token`, which the values file below names. The transcript
does not show the command that creates the Secret, because its value is the
token. Here it is, with the variable the script holds the token in. The token
never appears in the output.

```bash
kubectl -n p07-09-gl-runner create secret generic runner-token --from-literal=runner-registration-token= --from-literal=runner-token="$RTOK"
```

Step 4 has two namespaces, both at `restricted`. The manager runs in one. The
job Pods run in the other, so the Role that lets the runner drive them does
not reach the manager's namespace.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-gl-runner
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-gl-jobs
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: p07-09-job, namespace: p07-09-gl-jobs}
automountServiceAccountToken: false
```

The ServiceAccount `p07-09-job` is the identity of every job Pod. The values
file below names it as `service_account`, and its token is not mounted.

The runner comes from the `gitlab/gitlab-runner` chart at version 0.96.0.
Check the tarball's sha256 against the chart index before you install it.
The index lists this digest for 0.96.0:

```text
sha256:e5f3aab398fcc1d8bd4b76b289e18c428b6a7f6a9fbe2d5bfa1c138b02633d0e
```

The index is at [charts index][ref-7]. The runner image and the helper
image are pinned by digest in the values. The executor runs the helper
image as the `helper` container in every job Pod.

Here is the values file. It is complete. The executor settings sit inside
`runners.config`, which is the runner's TOML. The
[Kubernetes executor page][ref-6]
documents each key.

```yaml
gitlabUrl: http://GITLAB_ADDRESS
image:
  tag: alpine-v19.7.0@sha256:d98406bb9822398c685e22861fb70a0305f9bb6cd6c36138f862de91a4d7ead3
concurrent: 2
runners:
  secret: runner-token
  jobNamespace: p07-09-gl-jobs
  config: |
    [[runners]]
      [runners.kubernetes]
        namespace = "{{ default .Release.Namespace .Values.runners.jobNamespace }}"
        image = "alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2"
        helper_image = "registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.7.0@sha256:2a69e6be0adcf91963fe976c50afea278316ab4d6c22a2f99759c74c1c68b5db"
        service_account = "p07-09-job"
        automount_service_account_token = false
        privileged = false
        allow_privilege_escalation = false
        poll_timeout = 600
        cpu_request = "250m"
        memory_request = "512Mi"
        memory_limit = "1Gi"
        helper_memory_request = "64Mi"
        helper_memory_limit = "256Mi"
        service_memory_request = "16Mi"
        service_memory_limit = "64Mi"
        [runners.kubernetes.pod_security_context]
          run_as_non_root = true
          run_as_user = 65532
          run_as_group = 65532
          fs_group = 65532
          [runners.kubernetes.pod_security_context.seccomp_profile]
            type = "RuntimeDefault"
        [runners.kubernetes.build_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.build_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.helper_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.helper_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.init_permissions_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.init_permissions_container_security_context.capabilities]
            drop = ["ALL"]
        [runners.kubernetes.service_container_security_context]
          read_only_root_filesystem = true
          [runners.kubernetes.service_container_security_context.capabilities]
            drop = ["ALL"]
        [[runners.kubernetes.volumes.empty_dir]]
          name = "tmp"
          mount_path = "/tmp"
rbac:
  create: true
  rules:
    - {apiGroups: [""], resources: ["pods"], verbs: ["create", "delete", "get", "list", "watch"]}
    - {apiGroups: [""], resources: ["pods/attach", "pods/exec"], verbs: ["create", "delete", "get", "patch"]}
    - {apiGroups: [""], resources: ["pods/log"], verbs: ["get", "list"]}
    - {apiGroups: [""], resources: ["secrets"], verbs: ["create", "delete", "get", "update"]}
    - {apiGroups: [""], resources: ["configmaps"], verbs: ["create", "delete", "get", "list", "update"]}
    - {apiGroups: [""], resources: ["services"], verbs: ["create", "get"]}
    - {apiGroups: [""], resources: ["serviceaccounts"], verbs: ["get"]}
    - {apiGroups: [""], resources: ["events"], verbs: ["list", "watch"]}
serviceAccount:
  create: true
podSecurityContext:
  runAsUser: 100
  fsGroup: 65533
  seccompProfile:
    type: RuntimeDefault
resources:
  requests: {cpu: 100m, memory: 128Mi}
  limits: {memory: 256Mi}
```

The `rbac.rules` list is the documented verb list for the job namespace. It is
not left empty. With an empty list, the chart grants every verb on every
resource of the core API group in the job namespace, so the lab writes each
rule out.

The manager's own container keeps the chart's default for the root
filesystem, which is writable. The chart 0.96.0 exposes
`securityContext.readOnlyRootFilesystem`, with a default of `false`, and
mounts emptyDirs for its configuration. This part did not set it to `true` and
did not test that value, so the manager falls short of the read-only root in
the [security baseline](../01-core-workloads/01-pods.md#baseline). The two Part C
namespaces, `p07-09-gl-runner` and `p07-09-gl-jobs`, also have no default-deny
NetworkPolicy; Part A has one. [02.06](../02-networking/06-network-policies.md)
shows the pattern. Both gaps are listed under [Cited, not
run](#cited-not-run).

The TOML is the `config` string with the job namespace written out. The chart
writes that string into the manager's configuration:

```toml
[[runners]]
  [runners.kubernetes]
    namespace = "p07-09-gl-jobs"
    image = "alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2"
    helper_image = "registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v19.7.0@sha256:2a69e6be0adcf91963fe976c50afea278316ab4d6c22a2f99759c74c1c68b5db"
    service_account = "p07-09-job"
    automount_service_account_token = false
    privileged = false
    allow_privilege_escalation = false
    poll_timeout = 600
    cpu_request = "250m"
    memory_request = "512Mi"
    memory_limit = "1Gi"
    helper_memory_request = "64Mi"
    helper_memory_limit = "256Mi"
    service_memory_request = "16Mi"
    service_memory_limit = "64Mi"
    [runners.kubernetes.pod_security_context]
      run_as_non_root = true
      run_as_user = 65532
      run_as_group = 65532
      fs_group = 65532
      [runners.kubernetes.pod_security_context.seccomp_profile]
        type = "RuntimeDefault"
    [runners.kubernetes.build_container_security_context]
      read_only_root_filesystem = true
      [runners.kubernetes.build_container_security_context.capabilities]
        drop = ["ALL"]
    [runners.kubernetes.helper_container_security_context]
      read_only_root_filesystem = true
      [runners.kubernetes.helper_container_security_context.capabilities]
        drop = ["ALL"]
    [runners.kubernetes.init_permissions_container_security_context]
      read_only_root_filesystem = true
      [runners.kubernetes.init_permissions_container_security_context.capabilities]
        drop = ["ALL"]
    [runners.kubernetes.service_container_security_context]
      read_only_root_filesystem = true
      [runners.kubernetes.service_container_security_context.capabilities]
        drop = ["ALL"]
    [[runners.kubernetes.volumes.empty_dir]]
      name = "tmp"
      mount_path = "/tmp"
```

Install the chart into the manager namespace:

```bash
helm upgrade --install r ./gitlab-runner-0.96.0.tgz -n p07-09-gl-runner -f values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION|Release|Error)'
kubectl -n p07-09-gl-runner get pods
kubectl -n p07-09-gl-jobs get role -o json | jq -r '.items[] | .metadata.name as $n | .rules[] | "\(.resources|join(",")): \(.verbs|join(","))"'
glapi GET "/runners/all" | jq -c '.[] | {description, runner_type, status, online}'
```

<!-- gate: output -->
```
Release "r" does not exist. Installing it now.
NAME: r
NAMESPACE: p07-09-gl-runner
STATUS: deployed
REVISION: 1

# ...
NAME                               READY   STATUS    RESTARTS   AGE
r-gitlab-runner-65cff5fcbb-8brc2   1/1     Running   0          66s

# ...
pods: create,delete,get,list,watch
pods/attach,pods/exec: create,delete,get,patch
pods/log: get,list
secrets: create,delete,get,update
configmaps: create,delete,get,list,update
services: create,get
serviceaccounts: get
events: list,watch

# ...
{"description":"p07-09 kubernetes executor","runner_type":"project_type","status":"online","online":true}
```

The runner registered as online. The Role in `p07-09-gl-jobs` carries the
verbs the page documents, and no others. The runner's ServiceAccount uses
that Role to create and drive job Pods in that namespace.

#### Part C, step 5: one pipeline on the Kubernetes executor

The step commits the Part B pipeline through the API: the same
`.gitlab-ci.yml` and `ci/templates.yml`, shown in full in step 14, together
with the catalog source. The commit came back as:

<!-- gate: output -->
```
{"short_id":"e0e01d7b","title":"catalog and its pipeline","lines_added":542}
```

The `lines_added` figure counts every file in the commit, so it says nothing
about the pipeline file alone. The job list is the evidence. Read it with:

```bash
glapi GET "/projects/$PID/pipelines/$PL/jobs?per_page=20" | jq -r 'sort_by(.id) | .[] | "\(.stage)\t\(.name)\t\(.status)\t\(.duration // 0 | floor)s\t\(.runner.description // "-")"'
```

<!-- gate: output -->
```
verify  dockerfile-lint success 11s p07-09 kubernetes executor
verify  secrets success 8s  p07-09 kubernetes executor
verify  vet success 40s p07-09 kubernetes executor
test    unit    success 39s p07-09 kubernetes executor
build   build   success 35s p07-09 kubernetes executor
build   smoke   success 7s  p07-09 kubernetes executor
deploy  deploy-staging  manual  0s  -
```

<!-- gate: output -->
```
pipeline status: success after 142 seconds
```

Six jobs passed on the Kubernetes executor. `deploy-staging` stayed manual,
and it never ran, so it has no runner. The pipeline finished in 142 seconds.

While the jobs ran, the runner created Pods in `p07-09-gl-jobs`. Each job
Pod has a `build` container and a `helper` container. A job with a service
adds one more container, named after the service's alias. The real Pod
names carry the runner's ID and a job suffix, and the script replaces them
with `runner-...`. The lab lists the distinct container sets it saw:

```bash
sort -u pods-seen.txt | sed 's/-[a-z0-9]*$//' | sort -u | head -12
```

<!-- gate: output -->
```
runner-...: containers build,helper
runner-...: containers build,helper,web
```

The script's `jq` step writes each Pod's name as `runner-...`, so the two
lines are the two shapes of Pod, not six Pods. Most have `build` and `helper`
only. The `smoke` job declares a service, so its Pod has a third container,
`web`, which is the service named by its alias. The service container is the
one the security context covers below.

The lab saved one Pod's spec as the runner wrote it. The `memory_limits`
block is left out here, because it is not part of the security context:

```bash
tail -1 pod-sample.txt | jq .
```

<!-- gate: output -->
```
{
  "pod": "runner-j3i0jgte-project-",
  "podSecurity": {
    "fsGroup": 65532,
    "runAsGroup": 65532,
    "runAsNonRoot": true,
    "runAsUser": 65532,
    "seccompProfile": {
      "type": "RuntimeDefault"
    }
  },
  "build": {
    "allowPrivilegeEscalation": false,
    "capabilities": {
      "drop": [
        "ALL"
      ]
    },
    "privileged": false,
    "readOnlyRootFilesystem": true,
    "runAsGroup": 65532,
    "runAsUser": 65532
  },
# ...
  "automount": false
}
```

The Pod runs as UID and GID 65532 and never as root. Its seccomp profile is
`RuntimeDefault`. The `build` container has a read-only root filesystem, no
capabilities and no privilege escalation. `automount` is false, so the Pod
gets no ServiceAccount token.

#### Part C, steps 6 and 7: what the runner may do, and what it cost

Step 6 asks what the runner's ServiceAccount may do. Run the checks as an
administrator, and read each answer against the verb list above:

```bash
kubectl auth can-i create pods -n p07-09-gl-jobs --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i create pods -n p07-09-gl-runner --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i create clusterrolebindings --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i get secrets -n kube-system --as=system:serviceaccount:p07-09-gl-runner:r-gitlab-runner
kubectl auth can-i get secrets -n p07-09-gl-jobs --as=system:serviceaccount:p07-09-gl-jobs:p07-09-job
```

<!-- gate: output -->
```
yes

# ...
no

# ...
Warning: resource 'clusterrolebindings' is not namespace scoped in group 'rbac.authorization.k8s.io'

no

# ...
no

# ...
no
```

The answers are what the design needs. The runner can create Pods in the job
namespace. It cannot create Pods in its own namespace. It cannot create
cluster role bindings, which would let it grant itself more. It cannot read
Secrets in `kube-system`. The job ServiceAccount, `p07-09-job`, reads no
Secrets in its own namespace, so a job that runs code cannot use it to read
the lab's tokens.

Step 7 measures what the stack cost on the runner VM:

```bash
docker stats --no-stream --format '{{.Name}}: {{.MemUsage}} ({{.MemPerc}})' p07-09-gitlab bookstore-control-plane
```

<!-- gate: output -->
```
p07-09-gitlab: 2.686GiB / 6GiB (44.76%)
bookstore-control-plane: 891.2MiB / 15.61GiB (5.58%)
```

The footprint lines the lab recorded after the run:

<!-- gate: output -->
```
MemAvailable now: 11257 MiB
Pods on the node, peak (memory.peak, which counts page cache): 1678 MiB
GitLab container, anonymous memory now: 2396 MiB
GitLab container, memory.peak (counts page cache): 3912 MiB
total script time: 502 seconds
```

GitLab CE held 2.5 GiB when it became ready (step 2). After the pipeline had
run it held 2.7 GiB, and 2396 MiB of that was anonymous memory, which cache
cannot give back. Its `memory.peak` was 3912 MiB. That figure counts page
cache, so read it as a ceiling and not as the working set. The kind node
container used 891 MiB, and the Pods on the node peaked at 1678 MiB. At the
end the runner VM had 11257 MiB available.

Together, GitLab and the kind node held about 3.6 GiB of the runner's 16 GiB.
That is the cost this part measured, and it is why the 7000 MiB check exists.

Part C builds no image. A job here cannot run `docker build`, because the job
Pod has no Docker daemon to talk to and `privileged` is false. Image builds
belong to chapter [07.08](08-image-builds-and-registry-operations.md), which covers the rootless
path that the Jenkins part uses.


### The executor, explained from its configuration

Each setting below is in the TOML shown above, or is named as not set. The
[Kubernetes executor page][ref-6] documents every key.

**`pod_security_context`** sets the Pod-level fields: a non-root user and
group of 65532, `fs_group` 65532 for the job volumes, and the `RuntimeDefault`
seccomp profile. These are the `podSecurity` fields in the Pod sample.

**The four container security contexts** cover `build`, `helper`, the
service containers and `init_permissions`. Each one sets
`read_only_root_filesystem = true` and drops all capabilities. The
`init_permissions` context is the one `restricted` refused first. The first
attempt in the run was refused because the `init-permissions` container had
no security context of its own. Pod Security checks each container on its
own, so each one needs a context.

**`allow_privilege_escalation = false` and `privileged = false`** apply to
every job. The `build` container in the Pod sample reports both.
`privileged = true` would ask for privileged job containers, which the
`restricted` job namespace refuses. The TOML and the namespace label say the
same thing, and the label is the one that still holds if someone edits the
TOML.

**`read_only_root_filesystem` with a `/tmp` emptyDir.** The root filesystem of
each container is read-only. The `volumes.empty_dir` entry mounts a writable
`/tmp` for scratch files. The run showed the cost of a read-only root: jobs
whose image set no `HOME` failed until `HOME` was `/tmp`.

**Requests and limits.** `cpu_request`, `memory_request` and `memory_limit` set
the resources of the `build` container, and the `helper_` and `service_`
variants set them for the other two. They give each job Pod the requests and
the memory limit that the baseline asks for, so one job cannot take the
node's memory.

**`service_account` and `automount_service_account_token`.** Job Pods use
`p07-09-job`. Part C step 6 showed that this ServiceAccount reads no Secrets
in the job namespace. The runner also turns off the token mount, and the Pod
sample shows `automount` as false.

**`poll_timeout`** is how long the runner tries to connect to the container
of a job Pod it just created before the job fails. The default is 180
seconds, and this file sets 600. The executor page says to use it for queueing
more builds than the cluster can handle at a time. Raise it only when your job
Pods take longer than that to start.

**Docker-in-Docker is not used.** The executor page says that the
`docker:dind` image needs containers in privileged mode, and that a daemon
reached through `docker:dind` or `/var/run/docker.sock` has access to the
host kernel, so the Pod's limits do not bind the builds. A job here could not
start such a service under `privileged = false` and a `restricted` namespace.
The lab did not try it. Builds go to a rootless builder, as in Part A, and
[07.08](08-image-builds-and-registry-operations.md) teaches it.

**`allowed_images`** is not set here. It limits which images a job may name.
Without it, any image in the pipeline runs under the same security contexts.
Set it on a shared runner.

**`namespace_per_job`** gives each job its own namespace. This lab does not
use it, so every job shares `p07-09-gl-jobs`. It is not a free upgrade. The
[executor page][gl-exec] says it needs a ClusterRole and ClusterRoleBinding,
because the runner then creates, deletes and lists namespaces. That conflicts
with this part's control that the runner's Role lives in the job namespace and
nowhere else, so it trades a namespaced Role for cluster-wide rights. It is
cited, not run.

**`host_users = false`** turns on user namespaces for job Pods, which the
runner supports from version 19.6. This lab leaves it off. Turn it on only
after you have tested it on your nodes.

[ref-1]: https://docs.gitlab.com/install/requirements/
[ref-2]: https://docs.gitlab.com/omnibus/settings/memory_constrained_envs/
[ref-3]: https://docs.gitlab.com/install/docker/installation/
[ref-4]: https://docs.gitlab.com/user/profile/personal_access_tokens/#create-a-personal-access-token-programmatically
[ref-5]: https://docs.gitlab.com/api/users/#create-a-runner-linked-to-a-user
[ref-6]: https://docs.gitlab.com/runner/executors/kubernetes/
[ref-7]: https://charts.gitlab.io/index.yaml

## How it works under the hood

Two engines run builds on Kubernetes in this section. Jenkins runs a
controller that hands work to agent Pods. GitLab CI runs a runner that
creates one Pod per job. Both put the build in a Pod, and both depend on
the namespace and its Pod Security level to set the limits. The sections
below follow one build through each engine, then explain the two parts
that cause most of the trouble: the rootless image builder and the
namespace boundary.

The controller never builds. The chart sets `controller.numExecutors: 0`,
so the built-in node takes no work. Jenkins' guidance is to run builds on
agents, not on the built-in node
([controller isolation][u1]).

### The Kubernetes plugin loop

A pipeline step that needs an agent asks the Kubernetes cloud for one. The
cloud is part of the controller's configuration, and the plugin reads it
from the Configuration as Code files described below. The plugin creates a
Pod from the Pod template. The Pod goes into the agent namespace and runs
under the ServiceAccount the template names.

The agent container starts and connects back to the controller. The README
says that agents are launched as inbound agents, so the Pod dials in and the
controller does not reach into it. In the lab the cloud's `jenkinsTunnel`
points at the controller's agent Service on port 50000, which is the port
that the NetworkPolicy of step 2 opens to the builds namespace.

Each `container('name') { ... }` block in the Jenkinsfile runs its steps in
that named container. By default the plugin does this through the Kubernetes
API server, the equivalent of `kubectl exec`. That needs `pods/exec`, which the
chart's `schedule-agents` Role gives the controller's ServiceAccount in the
agent namespace. The README also describes a setting that avoids the API
server for these commands. The lab did not use it. A step in the `go`
container and a step in the `buildkit` container are two execs into two
containers of the same Pod.

When the build ends, the plugin stops the agent and deletes the Pod. After the
lab's build, the builds namespace held no Pods. The `podRetention` option
changes that default, and the lab did not set it
([Kubernetes plugin README][u-k8splug]).

The agent container is still named `jnlp`. The plugin README calls the name
a "historical name, kept for backward compatibility". Read it as the name of
the agent container, not as a description of what the container does. The
build containers sit next to it.

### JCasC and the sidecar reload

Jenkins settings that the chart manages live in Configuration as Code (JCasC)
files. The chart turns each key under `controller.JCasC.configScripts` into a
file under `/var/jenkins_home/casc_configs`. A sidecar, `kiwigrid/k8s-sidecar`
at tag 2.18.0 in the chart's default render, watches that directory and
reloads the Configuration as Code plugin when a file changes. A change to a
values file reaches the running controller through this path, so the values
file is the place to review a change to the controller's settings
([chart values][u3]).

Two JCasC sources that set the same key stop the controller from starting.
The lab hit this with `disableRememberMe`: the chart's default config and a
configScript both set it, and Jenkins refused to boot with "Found conflicting
configuration". The fix was to remove the duplicate. Keep one owner for each
key.

### The runner loop in GitLab CI

The GitLab Runner's Kubernetes executor does the same job from the other side.
The runner takes a job from GitLab and creates a Pod in the job namespace.
The Pod has a `build` container, a `helper` container, and one container per
service ([executor docs][u-glexec]). Two settings govern the wait: the
runner checks the new Pod's status every `poll_interval` (3 s by default),
and it gives up connecting to the Pod's container after `poll_timeout` (180 s
by default; the lab sets 600).

The runner then attaches to the Pod. Its Role in the job namespace holds
`pods/attach` and `pods/exec`, which is how it reaches the containers. The job
script runs in the `build` container. The helper does the pre-build and
post-build steps: it clones the repository, restores the cache and downloads
artifacts before the script, and creates the cache and uploads artifacts
after it. When the job ends, the runner deletes the Pod, so nothing the job
left in the Pod survives unless the helper uploaded it.

The difference from Jenkins is where the state goes. A job starts from a new
Pod, so a file one job leaves in its Pod is not there for the next. Plan
backups around each engine's own store, not around the job Pods.

### Why rootless BuildKit needs SETUID, SETGID and no no-new-privs

A rootless builder starts a user namespace and writes a UID and GID mapping
into it. A process that maps more than its own ID needs `CAP_SETUID` and
`CAP_SETGID`, as the [user_namespaces(7) page][u10] says, and the image's
`newuidmap` and `newgidmap` helpers write the mapping for it. The
[BuildKit rootless docs][u4] describe the rootless mode and its caveats. They
do not name these capabilities, so the reasoning here rests on the lab's own
observations and on the Linux pages.

The lab showed one side of this. With `allowPrivilegeEscalation: false`,
`newuidmap` failed with "Could not set caps". That field sets the
no-new-privs flag on the container. With the flag set, the kernel does not let
a setuid helper or a file capability add privileges on `execve`, which the
[kernel's no_new_privs page][u11] states, so the helper runs without what it
needs. In this image the helpers are not setuid: `/usr/bin/newuidmap` has mode
0755. `getcap` on the pinned image (`v0.35.2-rootless`, the digest in the
Jenkinsfile) shows `cap_setuid=ep` on `newuidmap` and `cap_setgid=ep` on
`newgidmap`, so the helpers use file capabilities. That is also why
`drop: ["ALL"]` fails on its own: a file capability can grant a process only
what is in the container's bounding set, so SETUID and SETGID must stay in
it. The builder needs `allowPrivilegeEscalation: true`.

The other side is not in the committed transcript. In an earlier recording,
dropping every capability made the builder fail with "operation not
permitted". Dropping ALL removes SETUID and SETGID with the rest, which fits
that failure, but the final transcript has no probe that drops ALL and adds
nothing back, so read this as an observation from earlier runs and not as a
recorded result. The working form drops ALL and adds back exactly those two:
`drop: ["ALL"]` followed by `add: ["SETUID", "SETGID"]`. Nothing else comes
back.

The builder also needs writable paths when the root filesystem is read-only.
The lab mounted emptyDir volumes at `/tmp`, `/run/user/1000`,
`/home/user/.local/tmp` and `/home/user/.local/share/buildkit`.

### Why the namespace is the boundary

Pod Security applies to a namespace through its labels. The `restricted`
level is what you want for almost every workload. The agent namespace is
the exception, because the builder Pod needs a shape that `restricted`
refuses. The lab ran the agent namespace at `privileged` with a `baseline`
warning. A builder container with seccomp and AppArmor set to Unconfined is
refused by `restricted` and admitted at `privileged`
([Pod Security Standards][u5]).

Once the namespace is `privileged`, the controller's ServiceAccount can ask
for a Pod that the pod-level rules would normally refuse. The lab checked
this with a server dry run. The controller's identity could create a
privileged Pod with a hostPath in the agent namespace. The
`restrictedPssSecurityContext` setting on the cloud does not stop that. It
only fills in fields the Pod leaves unset, so a Pod that sets
`privileged: true` keeps it.

What narrows the gap is a ValidatingAdmissionPolicy bound to the agent
namespace. It refused the privileged hostPath Pod and still admitted the
builder's own shape, and a real second build ran under it. It is not a full
answer. Its exception keys on the container name and the image digest, but the
pinned image can still be given any command. The boundary is who may create
Pods in the namespace, and one namespace for each level of trust. The
namespace is the unit that the admission policy and the RBAC are written
against, so that is where the boundary has to sit.

## Production notes

> **In production:** serve the registry and the Jenkins URL over TLS. The
> lab's registry answered plain HTTP on `127.0.0.1`, and the push sent its
> basic-auth credential over that connection. A cluster needs TLS on both,
> with certificates that the builders and the controller trust.

> **In production:** the chart documents `controller.replicas` as "Max 1".
> Run one controller and do not promise high availability for it. A second
> controller is not a replica the chart manages. If the controller is down,
> builds wait, and the controller's home volume is the thing to protect
> ([chart values][u3]).

> **In production:** pin the plugins. The chart's `installPlugins` default
> pins four plugins: kubernetes 4568.v451eb_61b_83ea_, workflow-aggregator
> 608.v67378e9d3db_1, git 5.11.1 and configuration-as-code
> 2160.v83dd55ee0c65. With `installLatestPlugins: true`, the dependencies of
> those pins are fetched at their latest versions. Each pin is a version you
> chose, but a dependency is not. Review the plugin list on every chart
> upgrade, and record which plugins the controller runs.

> **In production:** set an authorization strategy and single sign-on before
> anyone else logs in. The chart's default configuration as code sets
> `authorizationStrategy: loggedInUsersCanDoAnything` with a local admin user,
> so every logged-in user is an administrator. Use matrix or role-based
> authorization and a security realm backed by your identity provider.

> **In production:** consider `installLatestPlugins: false`, which makes the
> chart download the minimum version of each dependency that the pinned
> plugins require, so the resolved list changes less between installs. Pinning
> alone does not freeze dependencies, and the resolved list matters: the
> [Jenkins security advisory of 2026-12-09][jk-adv] fixed the `git` plugin in
> 5.11.1 and the `git-client` plugin in 6.7.2. This lab pins `git` at 5.11.1,
> but `git-client` is a dependency that the values file does not pin. Compare
> the plugin list with advisories after each install.

> **In production:** back up `secrets/master.key` apart from the rest of the
> home. The Jenkins backup guide says the master key and
> `secrets/hudson.util.Secret` decrypt the stored credentials, so give them
> their own storage and their own access rule
> ([backing up Jenkins][u6]).

> **In production:** give each team its own agent namespace. The chart's
> `schedule-agents` Role lets the controller's ServiceAccount create,
> delete and delete in bulk (`deletecollection`) Pods, exec into them and read
> their logs in the agent namespace, and it is bound there when
> `agent.namespace` is set. One namespace per team keeps one
> team's Pods out of another team's reach. Do not put agents of different
> teams in one namespace and rely on the Jenkinsfile to keep them apart. The
> plugin README says untrusted actors must be denied even read-only access to
> the agent namespace, and an agent Pod must not run with a ServiceAccount
> that has permissions in its own namespace.

> **In production:** run one controller until you have measured a reason for
> more. A single controller is simpler to back up
> and to upgrade, and the lab's measurements apply to one. The controller's
> memory on the lab run was set with `-Xms256m -Xmx768m` and a 1536 Mi limit.
> The peak was 885 MiB with page cache counted, after two builds. Measure
> yours before you size it.

> **In production:** size runner concurrency from measured memory, not from
> the number of cores. In the lab the anonymous memory peaks of the agent
> containers were 76 MiB for `jnlp`, 696 MiB for `go` and 472 MiB for
> `buildkit`. The kind node container's highest sample was 2300 MiB. Set the
> namespace's ResourceQuota and the job limits to hold the peak of every job
> that can run at once, so one job cannot take the node.

> **In production:** hold the builds namespace with a policy, and keep the
> policy and the builder's pin together. The policy holds the namespace to
> baseline except the pinned builder, so apply it before the first build. Bump
> its digest when you bump `BUILDKIT`: the lab stops if the two differ. The
> second policy keeps other namespaces from becoming `privileged`, and it has
> to be adapted to the namespaces that your cluster already runs at that
> level, such as `kube-system` or a distribution's own. Only cluster-admin may
> create or label namespaces, or change the policy and its binding.

> **In production:** a registry mirror sits in front of the policy. If your
> clusters pull images through a mirror or a pull-through cache that rewrites
> the host or the tag, the policy still recognises the builder, because it
> compares only the digest at the end of the image reference. A reference with
> a tag and no digest does not match, and neither does an image built again
> with another digest. Check that your mirror keeps the digest, and keep the
> digest in the policy equal to the builder's pin.

> **In production:** pipelines that reach a cloud should use OIDC federation,
> not a stored key. GitLab can issue an OIDC token to a job with `id_tokens`,
> and Azure's workload identity federation "eliminates the need for secrets"
> for an Azure Resource Manager service connection. The cloud side needs the
> trust relationship set up first, and that is covered in
> [10.03, cloud identity][ch1003].

> **In production:** the GitLab Runner chart's `rbac.create` defaults to
> `false`. Turn it on only with rules you have written, and see the test
> questions below on the empty `rbac.rules` default.

## Cited, not run

Each item below is something this chapter describes and the lab did not run.
Each has its source.

- **The Azure Pipelines column and the `azure-pipelines.yml` translation**
  (stages, jobs, `dependsOn`, templates, environment approvals, workload
  identity federation). It needs an Azure DevOps organisation, which this
  chapter does not create. Sources, all read on 2026-12-21: the
  [stage][az-stage], [job][az-job] and [deployment][az-dep] schema pages, the
  [templates][az-tpl], [conditions][az-cond], [approvals][az-appr] and
  [environments][az-env] pages, [variable groups][az-vg], [connect to
  Azure][az-conn], the [agents][az-agents] and [Docker agent][az-docker]
  pages, and the [KEDA scaler][keda] for an agent pool.
- **OIDC federation from Jenkins or GitLab to the registry or a cloud.** The
  lab's registry takes an htpasswd password, so no token exchange ran, and no
  GitLab `id_tokens` job ran in Part C. Sources: [10.03][ch1003], the
  [GitLab CI/CD YAML reference][gl-yaml] for `id_tokens`, and [connect to
  Azure][az-conn].
- **Jenkins restore, a plugin upgrade or rollback, and Jenkins at fleet
  scale.** The backup is taken and listed, nothing is restored, and one
  controller ran. Sources: [backing up Jenkins][jk-backup] and [managing
  plugins][jk-plugins].
- **GitLab Runner `host_users = false` (runner 19.6 and later),
  `namespace_per_job`, and Docker-in-Docker builds on the runner.** The
  executor page documents them, and Part C turned none on. Source: the
  [Kubernetes executor page][gl-exec].
- **A read-only root filesystem on the GitLab runner manager, and
  default-deny ingress for the Part C namespaces.** The chart exposes
  `securityContext.readOnlyRootFilesystem` (default `false`), and Part C left
  it false. Neither a `true` value nor a NetworkPolicy in `p07-09-gl-runner`
  or `p07-09-gl-jobs` was tried. Source: the chart's values file at 0.96.0.
- **GitLab on its own Helm chart, or at size.** Part C ran the Omnibus CE
  container on the kind Docker network, with the memory-constrained settings.
  Sources: the [install requirements][gl-req] and the [memory-constrained
  settings][gl-mem].
- **gitlab-ci-local against a remote Docker engine, and every keyword beyond
  the ones the lab ran.** The README names no remote engine and has no
  keyword matrix, and the script refuses a remote engine. Only the
  multi-project `trigger:` no-op was shown. Sources: the [README][g-readme]
  and [`src/parser-includes.ts`][g-src].
- **The GitHub Actions (Actions Runner Controller), Tekton and Argo Workflows
  columns of the comparison table.** They are cited only. Sources: the
  [ARC page][arc], the [Tekton overview][tekton] and the [Argo Workflows
  concepts][argo]. [18.09][ch1809] owns the GitHub runner runs, and
  [12.07][ch1207] owns Tekton and Argo Workflows for ML pipelines. The
  "How secrets reach a job" cells for Tekton and Argo come from the projects'
  own pages ([Tekton Tasks](https://tekton.dev/docs/pipelines/tasks/) and the
  [Argo secrets page](https://argo-workflows.readthedocs.io/en/latest/walk-through/secrets/)),
  and nothing was run. The GitLab cell comes from the
  [CI/CD variables page](https://docs.gitlab.com/ci/variables/).
- **`hostCgroupNamespace` (Kubernetes 1.38 and later) and the `pods/dynamic`
  subresource with the `DynamicContainers` gate (alpha).** The policy's
  manifest lists both. Kubernetes 1.37, which the lab ran, has neither, so the
  rule for the field does nothing there and the `pods/dynamic` entry matches
  nothing, although the API server accepted the entry. The version of the
  field comes from the Kubernetes API types: the `release-1.37` branch of
  [`core/v1/types.go`][u-types137] has no `hostCgroupNamespace`, and the
  `release-1.38` branch has it, behind the `CgroupNamespacesSupport` gate
  ([`types.go` at 1.38][u-types138]). The Pod Security Standards page lists
  the field without a version. Sources, read on 2026-12-22: those two files,
  the [Pod Security Standards page][u5] and the [dynamic containers
  page][u-dyn], which gives alpha since 1.38 for `pods/dynamic`.
- **User namespaces for the agent Pods (`hostUsers: false`).** The lab did not
  set it, and the policy does not relax `runAsNonRoot`, `runAsUser` or
  `procMount` for such a Pod as Pod Security does. The failure to start such a
  Pod on kind is recorded in [05.02][ch0502un],
  and this chapter did not repeat it. Source, read on 2026-12-22: the
  [user namespaces page][u-userns].
- **The default level of a namespace with no `enforce` label.** The
  `PodSecurity` admission plugin applies the `defaults` of its configuration,
  and the page lists `privileged` as the default level. Source, read on
  2026-12-22: the [page on enforcing standards with the admission
  controller][u-psacfg]. The stock-cluster trial is not part of the recorded
  lab.
- **A registry mirror that rewrites image names in front of the policy.** The
  lab ran only a server dry run with a made-up registry host (the probe
  `builder-mirrored-host`), and no Pod pulled an image through a mirror.

[az-env]: https://learn.microsoft.com/en-us/azure/devops/pipelines/process/environments
[az-vg]: https://learn.microsoft.com/en-us/azure/devops/pipelines/library/variable-groups
[az-conn]: https://learn.microsoft.com/en-us/azure/devops/pipelines/library/connect-to-azure
[gl-yaml]: https://docs.gitlab.com/ci/yaml/
[gl-exec]: https://docs.gitlab.com/runner/executors/kubernetes/
[gl-req]: https://docs.gitlab.com/install/requirements/
[gl-mem]: https://docs.gitlab.com/omnibus/settings/memory_constrained_envs/
[jk-backup]: https://www.jenkins.io/doc/book/system-administration/backing-up/
[jk-adv]: https://www.jenkins.io/security/advisory/2026-12-09/
[jk-plugins]: https://www.jenkins.io/doc/book/managing/plugins/
[arc]: https://docs.github.com/en/actions/concepts/runners/actions-runner-controller
[tekton]: https://tekton.dev/docs/concepts/overview/
[argo]: https://argo-workflows.readthedocs.io/en/latest/workflow-concepts/

## Quick Reference

Install the Jenkins controller from the chart, with the chart pinned to
5.15.20 and the values file reviewed before the install:

```bash
helm upgrade --install j ./jenkins-5.15.20.tgz -n p07-09-jenkins -f values.yaml --set-file controller.JCasC.configScripts.jobs=jobs.yaml --wait --timeout 9m 2>&1 | grep -E '^(NAME|STATUS|REVISION|Release|Error)'
```

Check what the controller's ServiceAccount may do. Each line should answer
no for a permission the controller should not hold. Here it must not read
secrets in the builds namespace:

```bash
kubectl auth can-i get secrets -n p07-09-builds --as=system:serviceaccount:p07-09-jenkins:j-jenkins
```

Back up the controller's home, then check what the archive holds. The
archive is a tar of `config.xml`, `jobs` and `secrets` from `$JENKINS_HOME`.
It holds `secrets/master.key`, so limit who can read it. The listing shows
what it contains:

```bash
kubectl -n p07-09-jenkins exec j-jenkins-0 -c jenkins -- tar -czf - -C /var/jenkins_home config.xml jobs secrets > jenkins-home.tgz
tar -tzf jenkins-home.tgz | grep -E '^(config.xml|jobs/catalog-ci/(config.xml|builds/1/build.xml)|secrets/(master.key|hudson.util.Secret))$'
```

List the GitLab jobs and stages that gitlab-ci-local reads, without running
them:

```bash
(cd pipeline && gitlab-ci-local --list 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')
```

A minimal agent Pod fragment for the Kubernetes plugin's `yaml` option. It
is a fragment, so it has no `kind:` line. It carries the baseline:

```yaml
metadata:
  labels:
    app: jenkins-agent
spec:
  automountServiceAccountToken: false
  serviceAccountName: p07-09-agent
  securityContext:
    runAsNonRoot: true
    runAsUser: <UID the image declares>
    runAsGroup: <GID the image declares>
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: jnlp
      image: <agent image, pinned by digest>
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources: {}  # requests and a memory limit, per 01.03
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The runner's security settings in `config.toml`, for the Kubernetes
executor. Keep the job namespace separate from the runner's own namespace,
and keep the job ServiceAccount free of rights in its own namespace:

```toml
[[runners]]
  executor = "kubernetes"
  [runners.kubernetes]
    namespace = "<job namespace>"
    service_account = "<job ServiceAccount>"
    privileged = false
    [runners.kubernetes.pod_security_context]
      run_as_non_root = true
      run_as_user = 65532
      run_as_group = 65532
```

Show the guard on a cluster: the policies and their bindings, then the dry run
of a refused Pod as the controller's identity (`evil.yaml` is the Pod of step
11):

```bash
kubectl get validatingadmissionpolicy,validatingadmissionpolicybinding
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml
```

Checklist before a Jenkins or GitLab change reaches a cluster:

- The namespace has the Pod Security labels you chose, and the level matches
  what the builder needs. Only the agent namespace is `privileged`.
- No Pod in a `restricted` namespace sets `privileged`, a hostPath or host
  networking.
- The top-level plugins, the chart and every image are pinned by version or
  digest, with the tag in a comment. The resolved plugin list is recorded and
  reviewed on each upgrade, because the dependencies float.
- The controller's ServiceAccount cannot read Secrets in the agent namespace.
  Anyone who can create a Pod there can still mount a Secret that sits there,
  so only trusted Jenkinsfile authors may, or the Secret is replaced by OIDC.
- The job ServiceAccount has no rights in its own namespace.
- A ValidatingAdmissionPolicy holds the agent namespace to baseline and
  refuses everything beyond it except the pinned builder, which it names by
  container name and image digest. Apply it before the first build, move its
  digest with the builder's pin, and let only cluster-admin change it, its
  binding or the namespace labels. It does not limit what the builder runs, so
  it is not a boundary by itself.
- `master.key` is in a backup that is stored apart from the job
  configuration.
- One agent namespace per team, and none shared between teams.
- Any cloud credential comes from OIDC federation, not from a stored key.
- The recorded image digest is checked against the registry after each push.

## Test your understanding

1. A Jenkinsfile author can still reach the host from a privileged agent
   namespace, even with `restrictedPssSecurityContext` on the cloud. Why, and
   what does the ValidatingAdmissionPolicy change?

    <details><summary>Show answer</summary>

    The namespace is `privileged`, so Pod Security does not refuse a privileged
    or hostPath Pod there. `restrictedPssSecurityContext` only sets fields the
    Pod leaves unset, so a Pod that asks for `privileged: true` keeps it. The
    ValidatingAdmissionPolicy bound to the namespace holds it to baseline
    except the pinned builder, and it refused the hostPath shape while it still
    admitted the builder's own shape and a real second build. It narrows the
    gap the namespace label leaves open. It does not close it, because the
    exception is for the pinned image and not for its command.

    </details>

2. The policy admits the pinned builder with `Unconfined` seccomp and
   AppArmor. What does it still not stop, and what is the real boundary?

    <details><summary>Show answer</summary>

    It does not stop anyone who may create a Pod in the namespace from giving
    the pinned image any command. The probe `limit-builder-command` is
    admitted, and a Jenkinsfile runs its shell steps inside the builder with
    exec, which no admission policy sees. It checks none of the command, args,
    environment, ServiceAccount name, node name, priority class, `runAsGroup` 0
    or token audience, and not the image of the other containers. It acts only
    on new and updated Pods, and it is a CEL copy of baseline that drifts when
    the standard changes. The real boundary is one namespace for each level of
    trust and RBAC that lets only the controller's ServiceAccount create Pods
    there. User namespaces (`hostUsers: false`) are a further layer to
    evaluate: 05.02 recorded such a Pod failing to start on kind, and this
    chapter did not try it.

    </details>

3. The lab's rootless builder drops ALL capabilities and adds two back. Which
   two, and what did the lab show about them?

    <details><summary>Show answer</summary>

    SETUID and SETGID. Writing the UID and GID mapping needs them. The lab's
    working form drops ALL, adds back exactly those two, and keeps
    `allowPrivilegeEscalation: true`. The committed transcript shows that
    turning escalation off makes `newuidmap` fail with "Could not set caps".
    Dropping every capability failed in an earlier recording that is not in
    the transcript, so the need for both capabilities is the reasoning from
    the Linux pages, backed by that earlier run.

    </details>

4. A Secret is mounted into a Pod in a shared namespace. What does the mount
   protect, and what does it not?

    <details><summary>Show answer</summary>

    The mount limits what the kubelet hands one Pod. It does not stop any other
    Pod created in that namespace from mounting the same Secret, because
    creating a Pod is enough. No right to read Secrets is needed. Protect it
    with one namespace for each level of trust, and control who can edit
    Jenkinsfiles.

    </details>

5. A GitLab job sets `needs: []`. What does that do?

    <details><summary>Show answer</summary>

    It starts the job at once, without waiting for the jobs in earlier stages.
    The job still runs in its own Pod, under the same Pod Security level as the
    rest of the namespace.

    </details>

6. The GitLab Runner chart's `rbac.rules` default is an empty list. Why is
   that a problem?

    <details><summary>Show answer</summary>

    With `rbac.create` on and the list empty, the chart renders one rule that
    grants every verb on every resource of the core API group in the job
    namespace, which includes Secrets. Once you add a rule, a field you leave
    out is a wildcard too: a missing or empty `apiGroups` means the core
    group, a missing `resources` means `*`, and a missing `verbs` means `*`.
    This is the chart's `templates/role.yaml` at 0.96.0. List every key in
    every rule, as the lab's values file does.

    </details>

7. Where does each engine keep its state, and what does that mean for backup?

    <details><summary>Show answer</summary>

    Jenkins keeps its jobs, configuration and secrets in `$JENKINS_HOME` on the
    controller's volume. Back that up, and keep `secrets/master.key` and
    `secrets/hudson.util.Secret` in a separate backup, since they decrypt the
    stored credentials. GitLab keeps its state in the GitLab server, not in the
    job Pods. The runner's job Pods are deleted after each job, so they hold
    nothing you need to back up.

    </details>

8. A build reports "built". What turns that into "verified" for the recorded
   digest?

    <details><summary>Show answer</summary>

    The digest the build recorded must equal the digest the registry reports
    for the pushed tag. The lab read the registry independently, with a
    request for the manifest, and compared its `Docker-Content-Digest` with the
    digest the build wrote to its artifact. A match is the verification. A
    build log that says it pushed is not.

    </details>

## Further reading

- Liz Rice, *Container Security* (O'Reilly, 2020; ISBN 9781492056706 for the
  paperback, and O'Reilly's online edition is at
  [oreilly.com/library/view/container-security][rice]). It covers container
  isolation, network security, secrets passed to containers and runtime
  protection, which are the parts this chapter relies on. That description is
  of the 2020 edition. A second edition by Liz Rice appeared in October 2025
  (O'Reilly, ISBN 9798341627697, [listing][rice2]), and this chapter has not
  read it.
- [Jenkins Helm chart values][u3].
  The chart's defaults, including the JCasC configScripts and the pinned
  plugins.
- [Jenkins Kubernetes plugin README][u2].
  The Pod loop, the security note and the `restrictedPssSecurityContext`
  behaviour.
- [Jenkins Configuration as Code][jcasc]. The project page of the plugin, for
  the settings the chart writes under `controller.JCasC.configScripts`.
- [GitLab Runner Kubernetes executor][u7].
  The settings, the Role the runner needs and the security context fields.
- [gitlab-ci-local README][u8].
  The local runner for GitLab CI files, at the version this section tested.
- [Azure Pipelines YAML schema, stages][u9].
  The keywords used in the cited comparison.
- [Pod Security Standards][u5].
  The levels, and why Unconfined seccomp is admitted only at `privileged`.
- [BuildKit rootless][u4].
  The rootless mode, its caveats and the upstream Kubernetes example.
- [ValidatingAdmissionPolicy][u-vap].
  The policy and binding objects, CEL variables and validation actions that
  step 11 uses. Read on 2026-12-22.
- [Pod Security admission][u-psa].
  How the levels are enforced, including the exemption for updates that
  change only metadata. Read on 2026-12-22.
- [Ephemeral containers][u-eph].
  The subresource, and the warning that some policies do not recognise them.
  Read on 2026-12-22.
- [User namespaces][u-userns].
  `hostUsers: false`, its version and runtime needs, and how Pod Security
  treats such a Pod. Read on 2026-12-22.
- [Dynamic containers][u-dyn].
  The alpha `pods/dynamic` subresource that the policy's last resource entry
  names. Read on 2026-12-22.

[rice]: https://www.oreilly.com/library/view/container-security/9781492056690
[rice2]: https://www.oreilly.com/library/view/container-security-2nd/9798341627697/
[jcasc]: https://www.jenkins.io/projects/jcasc/

[u1]: https://www.jenkins.io/doc/book/security/controller-isolation/
[u2]: https://github.com/jenkinsci/kubernetes-plugin/blob/master/README.md
[u3]: https://github.com/jenkinsci/helm-charts/blob/main/charts/jenkins/values.yaml
[u4]: https://github.com/moby/buildkit/blob/v0.35.2/docs/rootless.md
[u5]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[u-vap]: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
[u-psa]: https://kubernetes.io/docs/concepts/security/pod-security-admission/
[u-eph]: https://kubernetes.io/docs/concepts/workloads/pods/ephemeral-containers/
[u-userns]: https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/
[u-dyn]: https://kubernetes.io/docs/concepts/workloads/pods/dynamic-containers/
[ch0502un]: ../05-security/02-pod-security.md#user-namespaces
[u-psacfg]: https://kubernetes.io/docs/tasks/configure-pod-container/enforce-standards-admission-controller/
[u-types137]: https://github.com/kubernetes/api/blob/release-1.37/core/v1/types.go
[u-types138]: https://github.com/kubernetes/api/blob/release-1.38/core/v1/types.go
[u10]: https://man7.org/linux/man-pages/man7/user_namespaces.7.html
[u11]: https://docs.kernel.org/userspace-api/no_new_privs.html
[u6]: https://www.jenkins.io/doc/book/system-administration/backing-up/
[u7]: https://docs.gitlab.com/runner/executors/kubernetes/
[u8]: https://github.com/firecow/gitlab-ci-local/blob/4.79.1/README.md
[u9]: https://learn.microsoft.com/en-us/azure/devops/pipelines/yaml-schema/stages-stage
[ch1003]: ../10-cloud-and-managed-kubernetes/03-cloud-identity.md
[ch1809]: ../18-devsecops-practice/09-runners-and-repository-governance.md
[ch1207]: ../12-kubernetes-for-machine-learning/07-ml-pipelines-and-workflows.md
[u-k8splug]: https://github.com/jenkinsci/kubernetes-plugin/blob/master/README.md
[u-glexec]: https://docs.gitlab.com/runner/executors/kubernetes/
