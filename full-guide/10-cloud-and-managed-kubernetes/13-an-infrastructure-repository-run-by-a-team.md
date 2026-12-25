# An infrastructure repository run by a team

> A team plans on a pull request, approves and applies. This chapter runs that
> flow against one small environment and then breaks it: a second plan, two
> applies, a killed apply, a hand edit, lost state, a destroyed volume and a
> plan file that carries a secret. Each failure gets its recovery.

**Estimated time:** ~30 min read, ~10 min hands-on (the lab is scripted; its
runner job took about 4 minutes)

**Tier:** A (a kind cluster, no cloud account and no emulator). Run it only
against clusters you own.

**Prerequisites:**

- [Part 10 ch.02][c1002]: providers, state, and splitting state
- [Part 10 ch.07][c1007]: saved plans, plan JSON, `moved` and `import` blocks,
  write-only arguments
- [Part 14 ch.01][c1401] and [ch.07][c1407]: remote state, and plan on a pull
  request with apply after merge
- [Part 05 ch.01][c0501]: ServiceAccounts, Roles and RoleBindings
- a kind cluster from [00.07][c0007], `kubectl`, `jq`, `curl` and `unzip`

**You'll know after this:**

- give the plan job and the apply job different identities, and say what the
  read-only one can still read
- apply the plan that was reviewed and no other
- clear a lock that no process holds, and adopt the object it left behind
- detect a hand edit, and say what `ignore_changes` hides
- rebuild lost state without recreating anything
- refuse a plan that destroys a volume
- say what a saved plan file holds, and keep a password out of it

<!-- tags: security, devsecops, terraform, state, locking, drift, ci-cd, rbac, secrets, recovery -->

## Why this exists

The happy path of a team's infrastructure repository is short. Someone opens a
pull request, CI posts a plan, a colleague approves and CI applies.
[14.01][c1401] sets up remote state and [14.07][c1407] builds that pipeline
for AWS. Neither chapter shows a recorded run.

The work is in what goes wrong. A runner dies in the middle of an apply. Two
merges land together. Someone fixes production by hand. A state object is
deleted. This chapter records those failures and the recovery from each, on
objects in a kind cluster, so that you can repeat them for free.

It does not repeat what other chapters own. Splitting state is in
[10.02][c1002]. Policy scans, saved plans, `moved` and `import` are in
[10.07][c1007]. Modules, tests and OpenTofu are in [10.09][c1009].

## Mental model

Terraform holds three descriptions of an environment:

- **The code**, in Git. What you want.
- **The state**. What Terraform believes it manages: for each resource
  address, the identity of a real object and its last known attributes.
- **The real objects**. What exists.

A plan compares the three and lists the actions that would make the real
objects match the code. A saved plan file freezes that list. Every failure in
this chapter is a gap between two of the three, or between a saved plan and
the moment it is applied.

| Failure | What disagrees |
|---|---|
| A stale plan | the plan file and the state |
| A killed apply | the state and the real objects |
| A hand edit | the real objects, and both of the others |
| Lost state | the state is gone; code and objects remain |
| A destructive change | the code asks for more than the reviewer saw |

Two rules keep a team safe, and both are about the plan file:

1. **What is applied is what was reviewed.** The approval names one file.
2. **A plan that destroys data is refused by a machine**, not left to the
   eyes of a reviewer.

And one rule is about the state: **whoever can read it can read every secret
in it**.

## Threats and controls

| Threat | Control this chapter teaches | Deeper |
|---|---|---|
| A pull request job changes the environment | A plan identity with read verbs only | [05.01][c0501] |
| The plan identity, or a stolen token, reads secrets | A state namespace per environment; write-only values | [14.01][c1401] |
| Something other than the reviewed plan is applied | Approval by SHA-256 of the plan file | [18.08][c1808] |
| A crashed job leaves a lock and an untracked object | Prove the holder is gone, unlock by ID, import | [14.01][c1401] |
| A change outside Terraform goes unnoticed | A refresh-only plan, read as JSON | [14.07][c1407] |
| A merge deletes a volume | A check on the plan JSON | [10.07][c1007] |
| A plan file leaks a password or a CI token | Treat it as a secret; keep the token in the environment | [10.07][c1007] |

The plan job runs code from the branch under review, and Terraform can run
programs at plan time ([external data source][external]). So read access is
only as safe as the job that holds it: [18.08][c1808] takes the pipeline as
a target.

## Diagrams

The flow, with what each job may do:

```text
  pull request
       |
       v
  plan job            identity: plan-<env>   (get, list)
       |   terraform plan -lock=false -out=FILE
       v
  approval            a person approves sha256(FILE)
       |
       v
  apply job           identity: apply-<env>  (get, list, write, lock)
       |   refuse: other hash, destroyed volume, stale plan
       v
  cluster  <------>  state Secret + lock Lease, in their own namespace
```

Where each failure leaves you, and the way back:

```text
  lock held, no process   --> read holder, prove gone, force-unlock ID
  object, not in state    --> import block
  state deleted           --> push an export, or import every object
  hand edit               --> apply (revert)  or  change code + refresh-only
  plan destroys a volume  --> refuse it before apply
```

## Hands-on: one environment, and the ways its flow fails

The repository is [`examples/infra-repo/`][repo]:

```text
infra-repo/
  bootstrap/dev.yaml, prod.yaml   applied by the cluster owner, not by CI
  modules/app/main.tf             a ConfigMap, a Secret, a volume claim
  envs/dev/, envs/prod/           one root, one state, one lock file each
  rebuild/                        the apply wrapper you write
```

**Run it with its script.** The lab is one script, [`10-13.sh`][script]. From
the repository root, with `kubectl` pointing at a kind cluster:

```bash
bash full-guide/examples/security-lab/labs/10-13.sh
```

It refuses any context whose name does not start with `kind-`. It downloads
Terraform 1.14.8 and 1.15.0, checks each SHA-256, initialises with
`-lockfile=readonly`, creates five namespaces named `p10-13-*` and deletes
them on exit. Every secret value in it is made up.

The pull request, the approval and the apply are **functions of the script,
in one run**. A CI runner's cluster ends with its job, so nothing here hands a
plan from one machine to another. Each numbered step starts from a fresh
checkout and one successful apply.

The command blocks below are what the script prints as it runs them. They use
shell functions and variables from the script (`as`, `plan_job`, `apply_job`,
`$work`), so read them there; they are not for pasting into your own shell.
The script runs them in `envs/dev/` of its own copy of the repository. The
output blocks come from the [recorded transcript][transcript] of one
[run][run] on a GitHub-hosted runner. A line `# ...` marks lines left out.

### Lab header

- **Terraform 1.14.8** ([release][tfrel]), with `hashicorp/kubernetes`
  **3.6.0**, locked in each root. Newer Terraform releases exist. One check
  in step 5 is repeated with 1.15.0; nothing else was retested on them.
- **kind v0.33.0**, one node, Kubernetes v1.37.0, `kubectl` v1.37.2, on
  linux/amd64 with 4 vCPU and about 16 GiB of memory.
- **Cost:** none. No cloud account is involved.

The footprint of the recorded run, at its end: the node container, memory
pressure, and the script's working directory.

<!-- gate: output -->
```text
bookstore-control-plane: 576.7MiB / 15.61GiB
some avg10=0.00 avg60=0.00 avg300=0.00 total=3
full avg10=0.00 avg60=0.00 avg300=0.00 total=3
334M
```

**What did not work the first time.** The check that the plan identity is
refused the lock failed although the refusal happened: Terraform wraps its
error over several lines, and the check looked at one. A later check expected
the password to be gone from plan files once the Secret used a write-only
argument. It was not, and step 8 now records that.

### Step 0: the repository and its two identities

The module is the whole of an environment:

```hcl
# What one environment holds. The namespace itself, its Pod Security labels
# and the two CI identities are bootstrap: the cluster owner applies them
# (bootstrap/), so no pipeline identity can change its own permissions.

variable "namespace" {
  type = string
}

variable "log_level" {
  type    = string
  default = "info"
}

# The lab passes a made-up value. It lands in the state and in every saved
# plan, which is what chapter 10.13 shows.
variable "db_password" {
  type      = string
  sensitive = true
}

resource "kubernetes_config_map_v1" "settings" {
  metadata {
    name      = "settings"
    namespace = var.namespace
  }
  data = {
    log_level = var.log_level
    page_size = "20"
  }
}

resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "db"
    namespace = var.namespace
  }
  data = {
    password = var.db_password
  }
}

resource "kubernetes_persistent_volume_claim_v1" "orders" {
  # kind's default StorageClass binds a claim only when a Pod uses it, so
  # waiting for "Bound" here would wait until the apply times out.
  wait_until_bound = false

  metadata {
    name      = "orders"
    namespace = var.namespace
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    resources {
      requests = {
        storage = "64Mi"
      }
    }
  }
}
```

Each environment has a root of its own. This is `envs/dev/main.tf`; prod
differs only in its comment and its two namespace names.

```hcl
# The dev environment: its own root, its own state, its own identities.
terraform {
  required_version = "1.14.8"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.6.0"
    }
  }

  # State is a Secret, the lock a Lease, both in a namespace that holds nothing
  # else: reading state needs "list secrets", which RBAC grants for a whole
  # namespace. No credential is written here. Each CI job points
  # KUBE_CONFIG_PATH at its own identity, so the same code plans and applies.
  backend "kubernetes" {
    secret_suffix = "bookstore"
    namespace     = "p10-13-state-dev"
  }
}

provider "kubernetes" {}

variable "db_password" {
  type      = string
  sensitive = true
}

module "app" {
  source      = "../../modules/app"
  namespace   = "p10-13-dev"
  db_password = var.db_password
}
```

State is a **Secret** and the lock is a **Lease** (the
[kubernetes backend][backend]). No credential is written in the code. Each job
sets `KUBE_CONFIG_PATH` to its own identity, and the backend and the provider
both read it.

The namespaces and identities are bootstrap. The cluster owner applies them,
so no pipeline identity can widen its own permissions.

```yaml
# Bootstrap for the dev environment, applied by the cluster owner, not by CI:
# two restricted namespaces, the plan identity (reads) and the apply identity
# (reads and writes). Neither may touch namespaces or RBAC.
apiVersion: v1
kind: Namespace
metadata:
  name: p10-13-ci
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p10-13-dev
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p10-13-state-dev
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p10-13-ci
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p10-13-dev
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p10-13-state-dev
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: plan-dev
  namespace: p10-13-ci
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: apply-dev
  namespace: p10-13-ci
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tf-plan
  namespace: p10-13-dev
rules:
  # A refresh reads every managed object, the Secret included.
  - apiGroups: [""]
    resources: ["configmaps", "secrets", "persistentvolumeclaims"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tf-plan
  namespace: p10-13-dev
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: tf-plan
subjects:
  - kind: ServiceAccount
    name: plan-dev
    namespace: p10-13-ci
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tf-apply
  namespace: p10-13-dev
rules:
  - apiGroups: [""]
    resources: ["configmaps", "secrets", "persistentvolumeclaims"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tf-apply
  namespace: p10-13-dev
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: tf-apply
subjects:
  - kind: ServiceAccount
    name: apply-dev
    namespace: p10-13-ci
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tf-plan
  namespace: p10-13-state-dev
rules:
  # The backend lists Secrets to find the state. No lock: plan with -lock=false.
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tf-plan
  namespace: p10-13-state-dev
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: tf-plan
subjects:
  - kind: ServiceAccount
    name: plan-dev
    namespace: p10-13-ci
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: tf-apply
  namespace: p10-13-state-dev
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "create", "update"]
  - apiGroups: ["coordination.k8s.io"]
    resources: ["leases"]
    verbs: ["get", "create", "update"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: tf-apply
  namespace: p10-13-state-dev
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: tf-apply
subjects:
  - kind: ServiceAccount
    name: apply-dev
    namespace: p10-13-ci
```

All three namespaces enforce the `restricted` Pod Security level and deny all
Pod traffic with a [NetworkPolicy][c0206]; the one Pod, in step 7, needs no
network. Both ServiceAccounts set `automountServiceAccountToken: false`: no
Pod uses them, and the script asks for a one-hour token for each.
`bootstrap/prod.yaml` is the same file with `-dev` replaced by `-prod`.

```bash
for e in dev prod; do kubectl apply -f "$SRC/bootstrap/$e.yaml" | grep -cE 'created|unchanged|configured' | sed "s/^/$e: objects applied: /"; done
```

<!-- gate: output -->
```text
dev: objects applied: 16
prod: objects applied: 16
```

### Step 1: two identities, and what the read-only one can read

**Predict:** the plan identity can plan and cannot change anything. Can it
read the database password?

```bash
for who in plan-dev apply-dev; do
  for q in "get secrets -n p10-13-state-dev" "update secrets -n p10-13-state-dev" "create leases.coordination.k8s.io -n p10-13-state-dev" "get secrets -n p10-13-dev" "patch configmaps -n p10-13-dev" "get secrets -n p10-13-state-prod"; do
    printf '%-9s %-55s %s\n' "$who" "$q" "$(kubectl auth can-i $q --as=system:serviceaccount:p10-13-ci:$who)"
  done
done
```

<!-- gate: output -->
```text
plan-dev  get secrets -n p10-13-state-dev                         yes
plan-dev  update secrets -n p10-13-state-dev                      no
plan-dev  create leases.coordination.k8s.io -n p10-13-state-dev   no
plan-dev  get secrets -n p10-13-dev                               yes
plan-dev  patch configmaps -n p10-13-dev                          no
plan-dev  get secrets -n p10-13-state-prod                        no
apply-dev get secrets -n p10-13-state-dev                         yes
apply-dev update secrets -n p10-13-state-dev                      yes
apply-dev create leases.coordination.k8s.io -n p10-13-state-dev   yes
apply-dev get secrets -n p10-13-dev                               yes
apply-dev patch configmaps -n p10-13-dev                          yes
apply-dev get secrets -n p10-13-state-prod                        no
```

A pull request changes the default of `log_level` to `warn`, and the plan
identity plans it. It has no rights on Leases, so it plans with `-lock=false`.
The price is that such a plan can read state while an apply is writing it; the
staleness check of step 2 covers what happens next.

It also needs a state that exists. With no state Secret the backend first
writes an empty one, under the lock ([source][bstate]), and `-lock=false` does
not skip that. So in a new environment, and again after step 6 deletes the
state, `init` and `plan` are refused for this identity. Let the apply identity
run `terraform init` once first; the script does.

```bash
as plan-dev terraform plan -no-color -lock=false -out=pr.tfplan | grep -E 'will be|log_level|^Plan:'
```

<!-- gate: output -->
```text
  # module.app.kubernetes_config_map_v1.settings will be updated in-place
          ~ "log_level" = "info" -> "warn"
Plan: 0 to add, 1 to change, 0 to destroy.
```

This is deliberate: the plan identity tries to apply that file, first with the
lock and then without it.

```bash
as plan-dev terraform apply -no-color pr.tfplan 2>&1 | tee "$work/r1.log" | grep -A3 -E '^Error' | grep -v '^ *$' | cut -c1-200
as plan-dev terraform apply -no-color -lock=false pr.tfplan 2>&1 | tee "$work/r2.log" | grep -E '^Error|forbidden' | cut -c1-200
```

<!-- gate: output -->
```text
Error: Error acquiring the state lock
Error message: leases.coordination.k8s.io "lock-tfstate-default-bookstore" is
forbidden: User "system:serviceaccount:p10-13-ci:plan-dev" cannot get
resource "leases" in API group "coordination.k8s.io" in the namespace
"p10-13-state-dev"
# ...
Error: Failed to save state
Error saving state: secrets "tfstate-default-bookstore" is forbidden: User
Error: Failed to persist state to backend
Error: Failed to update Config Map: configmaps "settings" is forbidden: User "system:serviceaccount:p10-13-ci:plan-dev" cannot patch resource "configmaps" in API group "" in the namespace "p10-13-dev"
```

`-lock=false` gets past the Lease and no further. The control is RBAC, not the
lock: the API server refused the patch, and `log_level` stayed `info`.

Now the other half. The same identity reads the state Secret, unpacks it, and
then reads the live Secret:

```bash
as plan-dev kubectl -n p10-13-state-dev get secret tfstate-default-bookstore -o jsonpath='{.data.tfstate}' | base64 -d | gunzip |
  jq -r '.resources[] | select(.type == "kubernetes_secret_v1") | "from state: password=\(.instances[0].attributes.data.password)"'
as plan-dev kubectl -n p10-13-dev get secret db -o jsonpath='{.data.password}' | base64 -d; echo
```

<!-- gate: output -->
```text
from state: password=made-up-lab-password-1013
# ...
made-up-lab-password-1013
```

**Read-only is not harmless.** To refresh, the plan identity must read every
object it manages, and to plan it must read the state. `list` on Secrets
reveals their contents just as `get` does ([RBAC good practices][rbacgp]), and
a Role grants it for a whole namespace. So the state lives in a namespace that
holds nothing else, one per environment. In the app namespace the grant here
is wider than the provider needs: it reads these three types by name, so a plan
Role with `get` only and `resourceNames` (`settings`, `db`, `orders`) would
keep it from other Secrets, at the price of editing the Role when a resource is
added. The lab did not run that narrower Role. The state namespace still needs
`list`, and `resourceNames` cannot narrow the apply identity's `create`
([RBAC][rbacref]).

That separation is what keeps prod out of reach. This is deliberate:

```bash
as plan-dev kubectl -n p10-13-state-prod get secrets 2>&1 | cut -c1-200
```

<!-- gate: output -->
```text
Error from server (Forbidden): secrets is forbidden: User "system:serviceaccount:p10-13-ci:plan-dev" cannot list resource "secrets" in API group "" in the namespace "p10-13-state-prod"
```

### Step 2: apply the reviewed plan and no other

**Predict:** a second plan is offered under the first approval. A newer plan
is applied before an older approved one. Someone edits the object by hand
after the plan. Which of the three is refused, and by what?

The three jobs are three small functions of the script:

```bash
plan_job() { as plan-dev terraform plan -no-color -lock=false -out="$1" | grep -E '^Plan:|^No changes|Error'; }
approve() { sha256_of "$1" >approval; echo "approved: $1 sha256 $(cut -c1-16 approval)..."; }
apply_job() {
  echo "$(cat approval)  $1" | sha256sum -c - 2>&1 || { echo "refused: this is not the approved plan"; return 3; }
  as apply-dev terraform apply -no-color "$1" 2>&1 | grep -E '^Apply complete|^Error|stale'
  return "${PIPESTATUS[0]}"
}
```

The reviewer approves plan `a` (`log_level` to `warn`). Then, deliberately,
another commit (`debug`) is planned and offered under that approval:

```bash
plan_job a.tfplan; approve a.tfplan
plan_job b.tfplan; apply_job b.tfplan; echo "apply job exit=$?"
```

<!-- gate: output -->
```text
Plan: 0 to add, 1 to change, 0 to destroy.
approved: a.tfplan sha256 93abdefbf4c3f14d...
# ...
Plan: 0 to add, 1 to change, 0 to destroy.
b.tfplan: FAILED
sha256sum: WARNING: 1 computed checksum did NOT match
refused: this is not the approved plan
apply job exit=3
```

Both plans change one thing, so their summary lines are identical. A check on
the summary would have passed `b`. The hash does not.

Now `b` is approved and applied, and after it the older, approved `a`:

```bash
approve b.tfplan; apply_job b.tfplan; echo "apply job exit=$?"
approve a.tfplan; apply_job a.tfplan | tee "$work/stale.log"; echo "apply job exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
approved: b.tfplan sha256 4fed56f9c8b1974e...
b.tfplan: OK
Apply complete! Resources: 0 added, 1 changed, 0 destroyed.
apply job exit=0
# ...
approved: a.tfplan sha256 93abdefbf4c3f14d...
a.tfplan: OK
Error: Saved plan is stale
apply job exit=1
```

The approval was valid and Terraform still refused: the state had moved on
since `a` was planned ([source][stale]). The newer value survived.

Stale means the **state** changed. It says nothing about the real objects.
Here a plan sets `error`, and then someone edits two keys by hand:

```bash
plan_job c.tfplan; approve c.tfplan
kubectl -n p10-13-dev patch configmap settings --type=merge -p '{"data":{"log_level":"trace","page_size":"50"}}'; live
apply_job c.tfplan; echo "apply job exit=$?"; live
```

<!-- gate: output -->
```text
Plan: 0 to add, 1 to change, 0 to destroy.
approved: c.tfplan sha256 97c2764e3a5dc8c0...
# ...
configmap/settings patched
log_level=trace page_size=50
# ...
c.tfplan: OK
Apply complete! Resources: 0 added, 1 changed, 0 destroyed.
apply job exit=0
log_level=error page_size=50
```

The approved plan applied without a word. It overwrote the hand-edited key
that it was changing and left the other one. The reviewer had approved a diff
from `debug` to `error`; what happened was `trace` to `error`. Only a
comparison with the real objects finds that, which is step 5.

### Step 3: two applies at once

**Predict:** a second apply starts while the first is running. What happens if
it fails fast, and what happens if it waits?

The script keeps the first apply running by adding a `terraform_data` resource
that sleeps for 45 seconds, then plans twice and starts the first apply in the
background. The Lease shows who holds the lock:

```bash
plan_job first.tfplan
plan_job second.tfplan
kubectl -n p10-13-state-dev get lease lock-tfstate-default-bookstore -o json |
  jq '{holderIdentity: .spec.holderIdentity, lockInfo: (.metadata.annotations["app.terraform.io/lock-info"] | fromjson)}'
```

<!-- gate: output -->
```text
Plan: 1 to add, 1 to change, 0 to destroy.
# ...
Plan: 1 to add, 1 to change, 0 to destroy.
# ...
{
  "holderIdentity": "59ef75aa-b1e5-83d3-4e32-671a1792ecfd",
  "lockInfo": {
    "ID": "59ef75aa-b1e5-83d3-4e32-671a1792ecfd",
    "Operation": "OperationTypeApply",
    "Info": "",
    "Who": "runner@runnervmee2he",
    "Version": "1.14.8",
    "Created": "2026-12-24T04:47:26.107649867Z",
    "Path": ""
  }
}
```

`holderIdentity` is the lock ID. `Who` is a user and a host name, not a job, a
commit or a person. Put something that identifies the job where you can find
it, because step 4 needs it.

The second apply, deliberately, while the first still runs:

```bash
as apply-dev terraform apply -no-color second.tfplan 2>&1 | tee "$work/locked.log" | grep -E '^Error|ID:|Operation:|Who:'
```

<!-- gate: output -->
```text
Error: Error acquiring the state lock
Error message: the state is already locked by another terraform client
  ID:        59ef75aa-b1e5-83d3-4e32-671a1792ecfd
  Operation: OperationTypeApply
  Who:       runner@runnervmee2he
```

And the same apply, told to wait with [`-lock-timeout`][plancmd]:

```bash
as apply-dev terraform apply -no-color -lock-timeout=180s second.tfplan 2>&1 | tee "$work/waited.log" | grep -E '^Error|stale|^Apply complete'
grep -E '^Apply complete|^Error' first.log; live
```

<!-- gate: output -->
```text
Error: Saved plan is stale
# ...
Apply complete! Resources: 1 added, 1 changed, 0 destroyed.
log_level=warn page_size=20
```

It waited, got the lock and found its plan stale. Waiting does not queue a
saved plan; it only moves the failure. Run one apply per environment at a
time, and plan the second change again after the first has landed.

### Step 4: an apply killed half way

A pull request adds a volume claim and forgets
`wait_until_bound = false`, which defaults to `true`
([provider source][pvcsrc]). The kind StorageClass binds a claim only when a
Pod uses it, so the apply waits.

**Predict:** the apply job is killed while it waits. What is left in the
cluster, in the state and in the lock?

```bash
plan_job half.tfplan; approve half.tfplan
```

<!-- gate: output -->
```text
Plan: 1 to add, 0 to change, 0 to destroy.
approved: half.tfplan sha256 ebc078a6da124bd0...
```

This is deliberate, with `SIGKILL`, so that Terraform cannot clean up. While
the apply ran, the script noted its child processes, the provider plugins, in
`plugin_pids`:

```bash
kill -9 "$apply_pid"; sleep 10
grep -E 'Creating|Still creating|complete' half.log | head -4
kill -0 "$apply_pid" 2>/dev/null && echo 'terraform: running' || echo 'terraform: no process'
for p in $plugin_pids; do kill -0 "$p" 2>/dev/null && echo 'provider plugin: still running' || echo 'provider plugin: no process'; done
```

<!-- gate: output -->
```text
# ...
kubernetes_persistent_volume_claim_v1.exports: Creating...
kubernetes_persistent_volume_claim_v1.exports: Still creating... [00m10s elapsed]
kubernetes_persistent_volume_claim_v1.exports: Still creating... [00m20s elapsed]
terraform: no process
provider plugin: no process
```

Now read what is left:

```bash
kubectl -n p10-13-dev get pvc exports
as apply-dev terraform state list
```

<!-- gate: output -->
```text
NAME      STATUS    VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
exports   Pending                                      standard       <unset>                 36s
module.app.kubernetes_config_map_v1.settings
module.app.kubernetes_persistent_volume_claim_v1.orders
module.app.kubernetes_secret_v1.db
```

The claim exists. The state has never heard of it. The next run cannot even
get that far:

```bash
as apply-dev terraform plan -no-color 2>&1 | tee "$work/orphan.log" | grep -E '^Error|ID:|Operation:|Who:|Created:'
```

<!-- gate: output -->
```text
Error: Error acquiring the state lock
Error message: the state is already locked by another terraform client
  ID:        e8a6da11-7478-3899-1a16-c9c10780d1f2
  Operation: OperationTypeApply
  Who:       runner@runnervmee2he
  Created:   2026-12-24 04:48:16.411675079 +0000 UTC
```

The message is the same as in step 3, where the holder was alive. Terraform
cannot tell you which case you are in. **Find the holder before you unlock.**

```bash
kubectl -n p10-13-state-dev get lease lock-tfstate-default-bookstore -o json |
  jq -r '.metadata.annotations["app.terraform.io/lock-info"] | fromjson | "Who=\(.Who) Operation=\(.Operation) Created=\(.Created) ID=\(.ID)"'
echo "this host: $(uname -n)"
kill -0 "$apply_pid" 2>/dev/null && echo "pid $apply_pid is alive" || echo "pid $apply_pid is gone"
```

<!-- gate: output -->
```text
Who=runner@runnervmee2he Operation=OperationTypeApply Created=2026-12-24T04:48:16.411675079Z ID=e8a6da11-7478-3899-1a16-c9c10780d1f2
this host: runnervmee2he
pid 14344 is gone
```

Here the check is one process on one host. In CI it is the job: find the run
whose apply step was running at `Created` and confirm that it has ended. Check
for a surviving provider plugin too, since it is a separate process.

[`force-unlock`][unlock] takes the lock ID and does not touch infrastructure.
A wrong ID, deliberately, and then the right one:

```bash
as apply-dev terraform force-unlock -force 00000000-0000-0000-0000-000000000000 2>&1 | grep -E 'does not match|Failed'
id=$(lock_id); as apply-dev terraform force-unlock -force "$id" | head -1
```

<!-- gate: output -->
```text
Failed to unlock state: lock id "00000000-0000-0000-0000-000000000000" does not match existing lock
# ...
Terraform state has been successfully unlocked!
```

`-force` only skips the confirmation question. The lock is gone, and the state
is still wrong. Applying again, deliberately, without repairing it:

```bash
as apply-dev terraform apply -no-color -auto-approve 2>&1 | tee "$work/again.log" | grep -E '^Plan:|^Error|^Apply complete'
```

<!-- gate: output -->
```text
Plan: 1 to add, 0 to change, 0 to destroy.
Error: persistentvolumeclaims "exports" already exists
```

The repair is an [`import` block][c1007] plus the fix for the cause,
`wait_until_bound = false`, in the same change. The script writes:

```hcl
import {
  to = kubernetes_persistent_volume_claim_v1.exports
  id = "p10-13-dev/exports"
}
```

```bash
as apply-dev terraform apply -no-color -auto-approve 2>&1 | grep -E 'will be|^Plan:|^Error|^Apply complete'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
  # kubernetes_persistent_volume_claim_v1.exports will be updated in-place
Plan: 1 to import, 0 to add, 1 to change, 0 to destroy.
Apply complete! Resources: 1 imported, 0 added, 1 changed, 0 destroyed.
No changes. Your infrastructure matches the configuration.
plan exit=0
```

The proof that nothing was recreated is the UID of each object, read after the
kill and again after the repair:

```bash
echo "$before" >"$work/uids.before"; echo "$after" >"$work/uids.after"
paste -d' ' "$work/uids.before" <(cut -d' ' -f2 "$work/uids.after") | awk '{print $1, "before", substr($2,1,8), "after", substr($3,1,8)}'
```

<!-- gate: output -->
```text
ConfigMap/settings before 632d9db2 after 632d9db2
Secret/db before 58773dca after 58773dca
PersistentVolumeClaim/orders before 8ce87e9d after 8ce87e9d
PersistentVolumeClaim/exports before 92128331 after 92128331
```

### Step 5: a hand edit

The usual scheduled check is
`terraform plan -refresh-only -detailed-exitcode`. A
[refresh-only plan][plancmd] compares state with the real objects and ignores
unapplied code, and `-detailed-exitcode` returns 0 for an empty diff, 1 for an
error and 2 for changes. [14.07][c1407] acts on the 2.

**Predict:** what does this check return for an environment that nobody has
touched since its apply?

The script's `drift` function runs that command with the plan identity, saves
the plan, and prints the exit code beside the number of entries in the plan
JSON's `resource_drift` list, the changes found by refresh
([JSON format][jsonfmt]).

```bash
drift
terraform show -json "$work/drift.tfplan" | jq -r '.resource_drift[] | select(.type == "kubernetes_config_map_v1") | .change |
  "binary_data: \(.before.binary_data | tojson) -> \(.after.binary_data | tojson)", "labels: \(.before.metadata[0].labels | tojson) -> \(.after.metadata[0].labels | tojson)"'
```

<!-- gate: output -->
```text
refresh-only plan exit=2, objects in resource_drift: 3
binary_data: null -> {}
labels: null -> {}
```

Exit 2, three objects, and nobody changed anything. For the ConfigMap, empty
maps replaced nulls when the provider read it back. Record what the refresh
reads, once, and ask again:

```bash
as apply-dev terraform apply -no-color -refresh-only -auto-approve | grep -E '^Apply complete|^Error'; drift
```

<!-- gate: output -->
```text
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.
refresh-only plan exit=2, objects in resource_drift: 0
```

**Nothing is listed, and the exit code is still 2.** This is a bug in the
pinned version. Terraform 1.14 compares the two states in a way that can call
equal states different ([37406][i37406]). The [fix][pr37886] shipped in
[1.15.0][tf115], and 1.14.8 does not have it. The script's `drift_fixed`
function runs the same check with 1.15.0, on a copy of the checkout that
accepts that version, and writes no state:

```bash
drift_fixed
```

<!-- gate: output -->
```text
Terraform 1.15.0: refresh-only plan exit=0, objects in resource_drift: 0
```

The fix does not remove the first refresh-only apply: before it, 1.15.0 listed
the same three objects and exited 2. The nightly job of [14.07][c1407] also
pins 1.14.8. On this version judge by the list, or move the job to 1.15 or
later.

The signal that did follow reality was the list:

```bash
edit debug; drift
```

<!-- gate: output -->
```text
hand edit: log_level=debug
          ~ "log_level" = "info" -> "debug"
refresh-only plan exit=2, objects in resource_drift: 1
```

With 1.15.0, the same hand edit:

```bash
drift_fixed
```

<!-- gate: output -->
```text
Terraform 1.15.0: refresh-only plan exit=2, objects in resource_drift: 1
```

So alert on a non-empty `resource_drift`, keep exit 1 as "the check is
broken", and expect to run one refresh-only apply after objects are first
created.

There are two ways back. **Revert:** the code is right, so apply it.

```bash
as apply-dev terraform apply -no-color -auto-approve | grep -E 'log_level|^Plan:|^Apply complete'; live; drift
```

<!-- gate: output -->
```text
          ~ "log_level" = "debug" -> "info"
Plan: 0 to add, 1 to change, 0 to destroy.
Apply complete! Resources: 0 added, 1 changed, 0 destroyed.
log_level=info page_size=20
refresh-only plan exit=2, objects in resource_drift: 0
```

**Adopt:** the hand edit was right, so change the code to match. After the
same edit, with the default now `debug` in the module:

```bash
as plan-dev terraform plan -no-color -lock=false -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
drift
```

<!-- gate: output -->
```text
No changes. Your infrastructure matches the configuration.
plan exit=0
          ~ "log_level" = "info" -> "debug"
refresh-only plan exit=2, objects in resource_drift: 1
```

The normal plan is satisfied, because code and object agree. The state still
holds the old value until you record it:

```bash
as apply-dev terraform apply -no-color -refresh-only -auto-approve | grep -E '^Apply complete|^Error'; drift
```

<!-- gate: output -->
```text
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.
refresh-only plan exit=2, objects in resource_drift: 0
```

#### What `ignore_changes` hides

The third choice people reach for is to tell Terraform to stop looking
([`ignore_changes`][lifecycle]):

```bash
grep -A4 '"kubernetes_config_map_v1" "settings"' "$MODULE"
```

<!-- gate: output -->
```text
resource "kubernetes_config_map_v1" "settings" {
  lifecycle {
    ignore_changes = [data]
  }

```

```bash
edit trace
as plan-dev terraform plan -no-color -lock=false -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
drift
```

<!-- gate: output -->
```text
hand edit: log_level=trace
No changes. Your infrastructure matches the configuration.
plan exit=0
          ~ "log_level" = "debug" -> "trace"
refresh-only plan exit=2, objects in resource_drift: 1
```

The normal plan is silent and the refresh-only plan still lists the edit. Now
a pull request changes that field to `warn`, and it is merged and applied:

```bash
as apply-dev terraform apply -no-color -auto-approve | grep -E '^No changes|^Plan:|^Apply complete'; live
drift
```

<!-- gate: output -->
```text
No changes. Your infrastructure matches the configuration.
Apply complete! Resources: 0 added, 0 changed, 0 destroyed.
log_level=trace page_size=20
refresh-only plan exit=2, objects in resource_drift: 0
```

Two things went wrong quietly. The merged change never reached the cluster.
And **after that apply the scheduled check no longer lists the hand edit**:
the apply recorded `trace` in the state. `ignore_changes` on a whole `data`
map turns reviewed code into a comment. Use it only for a field that another
controller owns, and name the narrowest key you can.

### Step 6: lost state

**Predict:** the state Secret is deleted. Will a plain apply adopt the objects
that exist?

First keep an export: `terraform state pull`, which the script wraps in
`pull`. Then delete the Secret, deliberately:

```bash
pull "$work/export.tfstate"; state_meta "$work/export.tfstate"
kubectl -n p10-13-state-dev delete secret tfstate-default-bookstore
```

<!-- gate: output -->
```text
{"serial":2,"lineage":"adbab530","resources":3}
# ...
secret "tfstate-default-bookstore" deleted from p10-13-state-dev namespace
```

With no state, the plan identity cannot even plan, as step 1 said:

```bash
as plan-dev terraform plan -no-color -lock=false 2>&1 | tee "$work/nostate.log" | grep -A3 -E '^Error' | grep -v '^ *$' | cut -c1-200
```

<!-- gate: output -->
```text
Error: leases.coordination.k8s.io "lock-tfstate-default-bookstore" is forbidden: User "system:serviceaccount:p10-13-ci:plan-dev" cannot get resource "leases" in API group "coordination.k8s.io" in the 
```

`lineage` identifies one state history and `serial` counts its versions.
Meanwhile a merge added one more object, a ConfigMap called `flags`, which the
export does not know. Now a plain apply, deliberately:

```bash
as apply-dev terraform apply -no-color -auto-approve 2>&1 | tee "$work/blind.log" | grep -E '^Plan:|^Error|^Apply complete' | cut -c1-160
pull "$work/blind.tfstate"; state_meta "$work/blind.tfstate"
```

<!-- gate: output -->
```text
Plan: 4 to add, 0 to change, 0 to destroy.
Error: configmaps "settings" already exists
Error: secrets "db" already exists
Error: persistentvolumeclaims "orders" already exists
{"serial":2,"lineage":"931e2fb0","resources":1}
```

It adopts nothing. Terraform plans to create all four, fails on three names
and creates `flags`, leaving a **new** state history that holds one resource.
The Kubernetes API happens to refuse duplicate names. An API that allows them
would give you a second copy of everything.

#### With an export

```bash
as apply-dev terraform state push "$work/export.tfstate" 2>&1 | tee "$work/push.log" | grep -E 'lineage|serial|Failed'
```

<!-- gate: output -->
```text
Failed to write state: cannot import state with lineage "adbab530-1cc0-46d9-517b-8caabcdeaa8a" over unrelated state with lineage "931e2fb0-f109-0d46-febf-a83fe67048e9"
```

[`state push`][push] refuses a different lineage. `-force` disables that
check, so know what you overwrite: here, the only record of `flags`. Push,
then import that one object with an `import` block:

```bash
as apply-dev terraform state push -force "$work/export.tfstate" && echo pushed
as apply-dev terraform apply -no-color -auto-approve | grep -E 'will be|^Plan:|^Apply complete|^Error'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
pushed
  # kubernetes_config_map_v1.flags will be imported
Plan: 1 to import, 0 to add, 0 to change, 0 to destroy.
Apply complete! Resources: 1 imported, 0 added, 0 changed, 0 destroyed.
No changes. Your infrastructure matches the configuration.
plan exit=0
```

An export can also be too old. The script takes one, applies a change, and
tries to push it:

```bash
pull "$work/older.tfstate"
as apply-dev terraform apply -no-color -auto-approve | grep -E '^Apply complete|^Error'
as apply-dev terraform state push "$work/older.tfstate" 2>&1 | tee "$work/older.log" | grep -E 'lineage|serial|Failed'
```

<!-- gate: output -->
```text
Apply complete! Resources: 0 added, 1 changed, 0 destroyed.
Failed to write state: cannot import state with serial 4 over newer state with serial 5
```

The serial check protects a state that exists. An **empty** destination
accepts any export ([source][migrate]), so after a deletion nothing stops you
from pushing last month's. Compare dates yourself.

#### Without an export

Delete the state again and write one `import` block per object. The script
writes four, one for each address:

```hcl
import {
  to = module.app.kubernetes_config_map_v1.settings
  id = "p10-13-dev/settings"
}
import {
  to = module.app.kubernetes_secret_v1.db
  id = "p10-13-dev/db"
}
import {
  to = module.app.kubernetes_persistent_volume_claim_v1.orders
  id = "p10-13-dev/orders"
}
import {
  to = kubernetes_config_map_v1.flags
  id = "p10-13-dev/flags"
}
```

```bash
kubectl -n p10-13-state-dev delete secret tfstate-default-bookstore
as apply-dev terraform plan -no-color -out="$work/recover.tfplan" | grep -E 'will be|^ +[~+-] [a-z_]+ +=|^Plan:|^Error'
as apply-dev terraform apply -no-color "$work/recover.tfplan" | grep -E '^Apply complete|^Error'
as apply-dev terraform plan -no-color -detailed-exitcode | grep -E '^No changes|^Plan:'; echo "plan exit=${PIPESTATUS[0]}"
pull "$work/imported.tfstate"; state_meta "$work/imported.tfstate"
```

<!-- gate: output -->
```text
  # kubernetes_config_map_v1.flags will be imported
  # module.app.kubernetes_config_map_v1.settings will be imported
  # module.app.kubernetes_persistent_volume_claim_v1.orders will be updated in-place
      ~ wait_until_bound = true -> false
  # module.app.kubernetes_secret_v1.db will be updated in-place
      + wait_for_service_account_token = true
Plan: 4 to import, 0 to add, 2 to change, 0 to destroy.
Apply complete! Resources: 4 imported, 0 added, 2 changed, 0 destroyed.
No changes. Your infrastructure matches the configuration.
plan exit=0
{"serial":2,"lineage":"17809b01","resources":4}
```

The two "changes" set provider arguments that an import cannot read from an
object. All four objects kept their UIDs. This works when you can list what
the code manages and know the ID format of each type. Terraform
[1.14][tf114] can list existing objects with `terraform query`, but only for
types whose provider supports it, and `hashicorp/kubernetes` 3.6.0 supports
none.

### Step 7: a plan that destroys a volume

First the claim gets a real volume. A Job writes one made-up order to it.
It carries the Pod baseline of [01.01][c0101], mounts no token and runs in a
namespace that enforces `restricted`:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: write-order
  namespace: p10-13-dev
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: writer
          # busybox 1.37.0
          image: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
          command: ["sh", "-c", "echo order-1001 > /data/orders && cat /data/orders"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: orders
```

```bash
kubectl apply -f "$work/writer.yaml"
kubectl -n p10-13-dev wait --for=condition=complete job/write-order --timeout=180s
kubectl -n p10-13-dev logs job/write-order
kubectl get pv -o custom-columns=CLAIM:.spec.claimRef.name,STATUS:.status.phase,RECLAIM:.spec.persistentVolumeReclaimPolicy | grep -E 'CLAIM|orders'
```

<!-- gate: output -->
```text
job.batch/write-order created
job.batch/write-order condition met
order-1001
CLAIM    STATUS   RECLAIM
orders   Bound    Delete
```

The reclaim policy is `Delete`, the default of a
[StorageClass][sc]: delete the claim and the data goes with it.

**Predict:** a pull request adds `storage_class_name = "fast"` to the claim.
It looks like a setting. What does the plan do?

The check is a function over the plan JSON: any persistent volume resource
whose actions include `delete`. A replacement is `delete` plus `create` in
either order ([JSON format][jsonfmt]), so both are caught.

```bash
destroys() {
  terraform show -json "$1" | jq -r '.resource_changes[]
    | select(.type | startswith("kubernetes_persistent_volume"))
    | select(.change.actions | index("delete"))
    | "\(.address) actions=\(.change.actions | join(","))"'
}
```

This version misses one case: a plan that deletes a namespace resource takes
its claims with it and does not name them. The wrapper in
[Rebuild it](#rebuild-it) refuses that too.

```bash
as plan-dev terraform plan -no-color -lock=false -out=replace.tfplan | grep -E 'must be|forces replacement|^Plan:'
destroys replace.tfplan
```

<!-- gate: output -->
```text
  # module.app.kubernetes_persistent_volume_claim_v1.orders must be replaced
          ~ storage_class_name = "standard" -> "fast" # forces replacement
Plan: 1 to add, 0 to change, 1 to destroy.
module.app.kubernetes_persistent_volume_claim_v1.orders actions=delete,create
```

Terraform has its own guard, [`prevent_destroy`][lifecycle]. The same change
again, with it on the claim:

```bash
as plan-dev terraform plan -no-color -lock=false 2>&1 | tee "$work/prevent.log" | grep -E '^Error|cannot be destroyed|prevent_destroy' | head -3
```

<!-- gate: output -->
```text
Error: Instance cannot be destroyed
lifecycle.prevent_destroy set, but the plan calls for this resource to be
lifecycle.prevent_destroy or reduce the scope of the plan using the -target
```

It works, with one hole that the documentation states: the setting lives in
the resource block, so removing the block removes the guard.

```bash
as plan-dev terraform plan -no-color -lock=false -out=remove.tfplan | grep -E 'will be|because|^Plan:|^Error'
destroys remove.tfplan
```

<!-- gate: output -->
```text
  # module.app.kubernetes_persistent_volume_claim_v1.orders will be destroyed
  # (because kubernetes_persistent_volume_claim_v1.orders is not in configuration)
Plan: 0 to add, 0 to change, 1 to destroy.
module.app.kubernetes_persistent_volume_claim_v1.orders actions=delete
```

The plan goes through without an error, and the JSON check still finds it.
This is deliberate, to see what was at stake: apply that plan with no check.

```bash
as apply-dev terraform apply -no-color remove.tfplan | grep -E 'Destr|^Apply complete|^Error'
for i in $(seq 1 30); do kubectl get pv -o jsonpath='{.items[*].spec.claimRef.name}' | grep -qw orders || break; sleep 2; done
kubectl get pv -o jsonpath='{.items[*].spec.claimRef.name}' | grep -qw orders && echo 'volume: still there' || echo 'volume: deleted'
```

<!-- gate: output -->
```text
module.app.kubernetes_persistent_volume_claim_v1.orders: Destroying... [id=p10-13-dev/orders]
module.app.kubernetes_persistent_volume_claim_v1.orders: Destruction complete after 1s
Apply complete! Resources: 0 added, 0 changed, 1 destroyed.
volume: deleted
```

The order is gone. Keep `prevent_destroy` for the early, readable error, and
put the check on the plan JSON in the apply job. A pull request can edit that
too if it lives in the same repository, so require a code owner's review for
the wrapper and the workflow ([CODEOWNERS][ghowners]), or keep them in a
repository the pull request cannot change.

### Step 8: what a saved plan file holds

A saved plan is the thing you pass from the plan job to the apply job.
**Predict:** a plan that changes only a ConfigMap. Is the database password in
the file?

```bash
plan_job cm.tfplan
terraform show -json cm.tfplan | jq -r '.resource_changes[] | select(.change.actions != ["no-op"]) | "\(.address) \(.change.actions | join(","))"'
unzip -Z1 cm.tfplan
```

<!-- gate: output -->
```text
Plan: 0 to add, 1 to change, 0 to destroy.
module.app.kubernetes_config_map_v1.settings update
tfplan
tfstate
tfstate-prev
tfconfig/m-/main.tf
tfconfig/m-app/main.tf
tfconfig/modules.json
.terraform.lock.hcl
```

The file is a zip, and it carries the state. `hits` counts matching lines in
one member of it:

```bash
for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits cm.tfplan $m "$TF_VAR_db_password") line(s) with the password"; done
```

<!-- gate: output -->
```text
tfplan: 4 line(s) with the password
tfstate: 1 line(s) with the password
tfstate-prev: 1 line(s) with the password
```

`sensitive = true` hides a value from the screen, not from the file
([sensitive data][manage]).

The CI token can get in as well. Here the backend is given the plan identity's
token with `-backend-config`:

```bash
as plan-dev terraform init -no-color -lockfile=readonly -backend-config="$work/creds.tfbackend" | grep -E 'successfully'
plan_job token.tfplan
echo "tfplan in the plan file: $(hits token.tfplan tfplan "$token") line(s) with the token"
echo ".terraform/terraform.tfstate: $(grep -c -F "$token" .terraform/terraform.tfstate) line(s) with the token"
```

<!-- gate: output -->
```text
Terraform has been successfully initialized!
Plan: 0 to add, 1 to change, 0 to destroy.
tfplan in the plan file: 1 line(s) with the token
.terraform/terraform.tfstate: 1 line(s) with the token
```

The documentation warns of exactly this ([backend][backend]). Give credentials
to the backend through the environment, as the two roots here do.

A saved plan is therefore a secret. Do not attach it to a public repository's
run as an artifact, do not paste it into a ticket, restrict who can download
it and delete it after the apply.

#### Write-only values

A [write-only argument][manage] is sent to the provider and not stored, and an
ephemeral variable is never written to plan or state. [10.07][c1007]
introduces both; this step shows what switching an existing Secret leaves
behind. The script marks
`db_password` as `ephemeral = true` in the module and the root, and changes
the Secret:

```bash
grep -A10 '"kubernetes_secret_v1" "db"' "$MODULE"
```

<!-- gate: output -->
```text
resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "db"
    namespace = var.namespace
  }
  data_wo_revision = 1
  data_wo = {
    password = var.db_password
  }
}
```

```bash
plan_job wo.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits wo.tfplan $m "$TF_VAR_db_password")"; done
```

<!-- gate: output -->
```text
Plan: 0 to add, 2 to change, 0 to destroy.
tfplan: 4
tfstate: 1
tfstate-prev: 1
```

The plan that makes the switch still holds the old value, because it was
planned from the old state. An ephemeral value must be supplied at apply as
well as at plan. Deliberately without it, then with it:

```bash
(unset TF_VAR_db_password; as apply-dev terraform apply -no-color wo.tfplan 2>&1 | grep -A3 -E '^Error|^Apply complete' | grep -v '^ *$')
as apply-dev terraform apply -no-color wo.tfplan 2>&1 | grep -E '^Error|^Apply complete'
```

<!-- gate: output -->
```text
Error: No value for required variable
The ephemeral input variable "db_password" was set during the plan phase, and
so must also be set during the apply phase.
# ...
Apply complete! Resources: 0 added, 2 changed, 0 destroyed.
```

So the apply job needs the secret too, from its own secret store. Now the next
pull request, after the switch. `secret_in_state` prints key names, never
values:

```bash
secret_in_state
plan_job after.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits after.tfplan $m "$TF_VAR_db_password")"; done
```

<!-- gate: output -->
```text
keys of data in state: ["password"]
Plan: 0 to add, 1 to change, 0 to destroy.
tfplan: 1
tfstate: 1
tfstate-prev: 1
```

**Switching to `data_wo` did not remove the old value.** It stays in the state
and in every later plan file until the Secret is replaced. In provider 3.6.0
the read skips `data` once `data_wo_revision` is set, so what was there
remains ([source][secretsrc]). Replace the object once:

```bash
kubectl -n p10-13-dev get secret db -o jsonpath='uid before: {.metadata.uid}{"\n"}'
as apply-dev terraform apply -no-color -auto-approve -replace=module.app.kubernetes_secret_v1.db | grep -E '^Apply complete|^Error'
kubectl -n p10-13-dev get secret db -o jsonpath='uid after:  {.metadata.uid}{"\n"}'
secret_in_state
plan_job clean.tfplan; for m in tfplan tfstate tfstate-prev; do echo "$m: $(hits clean.tfplan $m "$TF_VAR_db_password")"; done
```

<!-- gate: output -->
```text
uid before: 93f12620-828d-4846-a3ce-537346c98a66
Apply complete! Resources: 1 added, 1 changed, 1 destroyed.
uid after:  fda9a374-8d51-4399-989a-b7dfe6df2925
keys of data in state: []
No changes. Your infrastructure matches the configuration.
tfplan: 0
tfstate: 0
tfstate-prev: 0
```

The replacement deletes the Secret and creates it again, so plan it like any
change that consumers can notice. Then rotate the password: old exports, state
versions and plan files still hold it.

One more path leads back. An import, as in step 6, has no write-only revision
yet and reads `data`:

```bash
as apply-dev terraform state rm module.app.kubernetes_secret_v1.db | tail -1
as apply-dev terraform apply -no-color -auto-approve | grep -E '^Apply complete|^Error'
secret_in_state
```

<!-- gate: output -->
```text
Successfully removed 1 resource instance(s).
Apply complete! Resources: 1 imported, 0 added, 1 changed, 0 destroyed.
keys of data in state: ["password"]
```

After any state recovery, replace imported Secrets again.

### Step 9: the two apply rules in one wrapper

The rules of steps 2 and 7 belong in the one command the apply job runs. That
wrapper is the exercise at the end of this chapter. In the script, `$SRC` is
`full-guide/examples/infra-repo` and `$work/answer.sh` is the decoded answer.
The shipped wrapper applies whatever it is given:

```bash
"$SRC/rebuild/check.sh"; echo "exit=$?"
```

<!-- gate: output -->
```text
pass: an approved plan is applied
pass: a new volume claim is not a destroyed one
FAIL: an approval for another plan is refused (wanted refused, got applied, exit 0)
FAIL: an empty approval is refused (wanted refused, got applied, exit 0)
FAIL: approved, but destroys a volume (delete): refused (wanted refused, got applied, exit 0)
FAIL: approved, but destroys a volume (replace): refused (wanted refused, got applied, exit 0)
FAIL: approved, but destroys a volume (replace-cbd): refused (wanted refused, got applied, exit 0)
FAIL: approved, but destroys a volume (pv): refused (wanted refused, got applied, exit 0)
FAIL: approved, but destroys a volume (namespace): refused (wanted refused, got applied, exit 0)
FAIL: a plan that cannot be read is refused (wanted refused, got applied, exit 0)
FAIL: a plan with no list of changes is refused (wanted refused, got applied, exit 0)
FAIL: a failing terraform show is refused (wanted refused, got applied, exit 0)
pass: a file swapped during the check is not applied
pass: terraform's exit code reaches the caller (a stale plan stays a failure)
failed: 10
exit=1
```

```bash
"$SRC/rebuild/check.sh" "$work/answer.sh"; echo "exit=$?"
```

<!-- gate: output -->
```text
pass: an approved plan is applied
pass: a new volume claim is not a destroyed one
pass: an approval for another plan is refused
pass: an empty approval is refused
pass: approved, but destroys a volume (delete): refused
pass: approved, but destroys a volume (replace): refused
pass: approved, but destroys a volume (replace-cbd): refused
pass: approved, but destroys a volume (pv): refused
pass: approved, but destroys a volume (namespace): refused
pass: a plan that cannot be read is refused
pass: a plan with no list of changes is refused
pass: a failing terraform show is refused
pass: a file swapped during the check is not applied
pass: terraform's exit code reaches the caller (a stale plan stays a failure)
failed: 0
exit=0
```

The checks use a fake `terraform`, so the script also runs the answer against
the real one, with an approved plan that drops the claim:

```bash
plan_job drop.tfplan; as apply-dev "$work/answer.sh" drop.tfplan "$(sha256_of drop.tfplan)"; echo "exit=$?"
kubectl -n p10-13-dev get pvc orders -o name
```

<!-- gate: output -->
```text
Plan: 0 to add, 0 to change, 1 to destroy.
refused: the plan destroys module.app.kubernetes_persistent_volume_claim_v1.orders
exit=4
persistentvolumeclaim/orders
```

## How it works under the hood

**Where state lives.** The Secret is named
`tfstate-{workspace}-{secret_suffix}`, here `tfstate-default-bookstore`. The
state is gzip-compressed in its `tfstate` key, which is why step 1 pipes it
through `gunzip`. The backend updates that Secret in place
([client source][client]): it keeps **no earlier versions**. A state too large
for one Secret is split into several ([backend][backend]). When a split state
shrinks, the backend deletes the extra Secrets ([client source][client]), and
the apply Role here has no `delete`; a state that large needs it.

**The lock.** A Lease named `lock-` plus the Secret name. Its
`holderIdentity` is the lock ID, and the details are JSON in the annotation
`app.terraform.io/lock-info` ([client source][client]). The Lease outlives the
process, which is step 4.

**Listing.** To find the state the backend lists Secrets
([source][bstate]). That is why the plan identity needs `list`, and why the
state namespace holds nothing else.

**Staleness.** A saved plan records the state it was made from. Terraform
compares that with the current state before it applies ([source][stale]). It
does not read the real objects again to decide.

**What a plan file keeps.** Besides the planned changes it holds two copies of
state, the configuration, the lock file and the backend settings from
`.terraform/terraform.tfstate` ([backends][backends]).

## Cited, not run

- **The GitHub side.** An [environment][ghenv] can require reviewers (up to
  six, one approval is enough) and prevent self-review; on the Free, Pro and
  Team plans required reviewers work only on public repositories.
  [CODEOWNERS][ghowners] lets admins require a code owner's approval before
  merge. [OIDC][ghoidc] replaces stored cloud keys. The AWS roles are in
  [14.07][c1407] and attacks on the pipeline in [18.08][c1808].
- **Plan and apply as separate jobs**, with the plan file passed as an
  artifact. Here they are functions of one run.
- **A narrower plan Role** in the app namespace (`get` with `resourceNames`).
- **A lock held from a second machine.** Both applies ran on one runner.
- **Large state split into several Secrets** ([backend][backend]).
- **Recovery from object versioning** on a cloud bucket. [14.01][c1401] owns
  it.
- **The prod root.** The lab applies its bootstrap and tests access to its
  state namespace, and never plans or applies it.
- **Newer Terraform** than 1.14.8. Only the drift check of step 5 was repeated,
  with 1.15.0.
- **arm64 and macOS.** Only linux/amd64 was recorded.

## Production notes

> **In production:** Keep state where earlier versions are kept, such as a
> versioned bucket ([14.01][c1401]). The backend used here keeps none, so
> export state on a schedule and protect the export like the state.

> **In production:** Allow one apply per environment at a time, in the CI
> system as well as with the lock. Record the job's run URL where the person
> who finds an orphaned lock can see it.

> **In production:** Give the plan and apply jobs short-lived identities.
> Treat the plan identity as a secret reader, and do not give it to code from
> forks.

> **In production:** Run the drift check between applies and alert on its list
> of changed objects. An apply can absorb a hand edit that nobody has looked
> at.

## Quick Reference

Placeholders, not captured output.

```bash
# plan for review (read-only identity)
terraform plan -lock=false -out=pr.tfplan
sha256sum pr.tfplan

# apply what was reviewed (apply identity), in a job where nothing else
# can write to the file
echo "<approved-sha256>  pr.tfplan" | sha256sum -c - && terraform apply pr.tfplan

# drift: judge by the list; before 1.15 the exit code misleads
terraform plan -lock=false -refresh-only -out=drift.tfplan
terraform show -json drift.tfplan | jq '.resource_drift // [] | length'

# a lock with no process behind it
terraform force-unlock <lock-id>

# destroyed volumes in a plan
terraform show -json pr.tfplan | jq -r '.resource_changes[]
  | select(.type | test("^kubernetes_(persistent_volume|namespace)"))
  | select(.change.actions | index("delete")) | .address'
```

Checklist:

- [ ] The plan identity has no write verb and no Lease verb, and the apply
      identity has initialised the state.
- [ ] State has a namespace or bucket per environment, with nothing else in it.
- [ ] The apply job refuses any file but the approved one.
- [ ] A destroyed volume stops the apply.
- [ ] One apply per environment at a time.
- [ ] Nobody unlocks before proving the holder has ended.
- [ ] Credentials reach the backend through the environment.
- [ ] Plan files are stored as secrets and deleted after use.
- [ ] State can be restored from an export or a version, and someone has tried.

## Test your understanding

1. A plan identity has only `get` and `list`. A security review calls it
   harmless. What can it read, and what limits it?

    <details><summary>Show answer</summary>

    Every Secret in the namespaces where it may `list`, including the state
    with its values. The namespace boundary limits it: a state namespace per
    environment keeps prod out.

    </details>

2. An apply job fails with `Saved plan is stale`. A colleague suggests
   `-lock-timeout`. Does that help?

    <details><summary>Show answer</summary>

    No. The state changed after the plan was made. Plan again and have the new
    file reviewed.

    </details>

3. The next run reports a lock held by `runner@<host>`. What do you do before
   `force-unlock`, and what is still wrong after it?

    <details><summary>Show answer</summary>

    Prove that the job or process that took it has ended. After the unlock,
    objects it created may be missing from the state; import them.

    </details>

4. Your nightly drift job opens an issue every night, and nobody changed
   anything. What do you check?

    <details><summary>Show answer</summary>

    Whether `resource_drift` in the plan JSON lists anything. Before Terraform
    1.15 the exit code can be 2 with an empty list, as in the recorded run.

    </details>

5. The claim has `prevent_destroy = true`. A pull request still deletes its
   volume. How?

    <details><summary>Show answer</summary>

    It removes the whole resource block, and the guard goes with it. A check on
    the plan JSON still sees the delete.

    </details>

6. You moved a password to `data_wo`. Is it out of your state?

    <details><summary>Show answer</summary>

    Not until the Secret has been replaced once, and not after a later import.
    Rotate the password too.

    </details>

## Further reading

- Yevgeniy Brikman, *Terraform: Up and Running*, 3rd edition (O'Reilly,
  2022), chapter 3, "How to Manage Terraform State".
- [kubernetes backend][backend] and [`state push`][push].
- [Manage sensitive data][manage]: ephemeral values and write-only arguments.
- [RBAC good practices][rbacgp]: why `list` on Secrets reads them.

## Rebuild it

Write the apply job's command. As shipped, [`apply.sh`][apply] runs
`terraform apply` on whatever file it is given:

```text
apply.sh PLANFILE APPROVED_SHA256
```

Acceptance checks:

- an approved plan is applied, and so is one that only creates a claim
- another hash, or an empty one, is refused
- an approved plan that deletes or replaces a volume claim, a volume or a
  namespace is refused
- a plan that cannot be read is refused, as is a failing `terraform show`
- a file swapped while the wrapper is reading it is not applied
- a failing apply stays a failure for the caller

[`check.sh`][check] takes the path of your wrapper. It puts a fake `terraform`
on `PATH`, so it needs no cluster, only `jq`. From the repository root:

```bash
mkdir -p ~/rebuild-10-13
cp full-guide/examples/infra-repo/rebuild/apply.sh ~/rebuild-10-13/
bash full-guide/examples/infra-repo/rebuild/check.sh ~/rebuild-10-13/apply.sh
```

In the recorded run the shipped file failed ten checks and the sealed answer,
base64 encoded under `rebuild/answer/` so that you do not read it by accident,
passed all fourteen.

[c0101]: ../01-core-workloads/01-pods.md
[c0007]: ../00-foundations/07-local-cluster-setup.md
[c0206]: ../02-networking/06-network-policies.md
[c0501]: ../05-security/01-authn-authz-rbac.md
[c1002]: 02-provisioning-and-iac.md
[c1007]: 07-iac-scanning-and-cloud-iam-guardrails.md
[c1009]: 09-terraform-modules-and-node-images.md
[c1401]: ../14-eks-in-production-a-to-z/01-terraform-state-in-production.md
[c1407]: ../14-eks-in-production-a-to-z/07-infrastructure-cicd-and-drift.md
[c1808]: ../18-devsecops-practice/08-the-pipeline-as-a-target.md
[repo]: ../examples/infra-repo/
[script]: ../examples/security-lab/labs/10-13.sh
[transcript]: ../examples/security-lab/evidence/10-13.txt
[apply]: ../examples/infra-repo/rebuild/apply.sh
[check]: ../examples/infra-repo/rebuild/check.sh
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51511795824
[tfrel]: https://github.com/hashicorp/terraform/releases/tag/v1.14.8
[backend]: https://developer.hashicorp.com/terraform/language/backend/kubernetes
[backends]: https://developer.hashicorp.com/terraform/language/backend
[plancmd]: https://developer.hashicorp.com/terraform/cli/commands/plan
[unlock]: https://developer.hashicorp.com/terraform/cli/commands/force-unlock
[push]: https://developer.hashicorp.com/terraform/cli/commands/state/push
[lifecycle]: https://developer.hashicorp.com/terraform/language/meta-arguments/lifecycle
[jsonfmt]: https://developer.hashicorp.com/terraform/internals/json-format
[manage]: https://developer.hashicorp.com/terraform/language/manage-sensitive-data
[external]: https://registry.terraform.io/providers/hashicorp/external/latest/docs/data-sources/external
[client]: https://github.com/hashicorp/terraform/blob/v1.14.8/internal/backend/remote-state/kubernetes/client.go
[bstate]: https://github.com/hashicorp/terraform/blob/v1.14.8/internal/backend/remote-state/kubernetes/backend_state.go
[stale]: https://github.com/hashicorp/terraform/blob/v1.14.8/internal/backend/local/backend_local.go
[migrate]: https://github.com/hashicorp/terraform/blob/v1.14.8/internal/states/statemgr/migrate.go
[i37406]: https://github.com/hashicorp/terraform/issues/37406
[pr37886]: https://github.com/hashicorp/terraform/pull/37886
[tf114]: https://github.com/hashicorp/terraform/blob/v1.14.0/CHANGELOG.md
[tf115]: https://github.com/hashicorp/terraform/blob/v1.15.0/CHANGELOG.md
[pvcsrc]: https://github.com/hashicorp/terraform-provider-kubernetes/blob/v3.6.0/kubernetes/resource_kubernetes_persistent_volume_claim_v1.go
[secretsrc]: https://github.com/hashicorp/terraform-provider-kubernetes/blob/v3.6.0/kubernetes/resource_kubernetes_secret_v1.go
[rbacgp]: https://kubernetes.io/docs/concepts/security/rbac-good-practices/#listing-secrets
[rbacref]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[sc]: https://kubernetes.io/docs/concepts/storage/storage-classes/
[ghenv]: https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments
[ghowners]: https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners
[ghoidc]: https://docs.github.com/en/actions/reference/security/oidc
