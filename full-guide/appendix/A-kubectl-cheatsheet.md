# Appendix A: `kubectl` cheatsheet

> A task-organized `kubectl` reference for this guide, current for Kubernetes
> **1.37** (flags checked against `kubectl` v1.37.2, the lab's client, and the
> embedded Kustomize v5.8.1; the latest 1.37 patch at writing was 1.37.4).
> Every command in sections 1 to 8, apart from the ones that steps 11a to 11i
> of the transcript added (explain `--max-depth`, KYAML, `custom-columns-file`
> and JSONPath), is one this guide actually uses; section 9 adds kuberc,
> plugins and krew, and says which parts were run. The conventions (distroless
> `kubectl debug`, the PSA-`restricted` `bookstore` namespace, Helm-pinned
> operator installs, the bootstrap order, server-side apply) are the guide's
> hard-won ones; they are called out where they matter, not invented here.
> Keep this open while you work; the **[Which chapter teaches
> this](#which-chapter-teaches-this)** table at the end maps every area back
> to the chapter that explains *why*.

This is a reference, not a tutorial. It does **not** follow the nine-section
chapter anatomy. `<NS>` = a namespace, `<POD>`/`<SVC>`/`<D>` = object names,
`<C>` = a container name. The running example is the **Bookstore** in the
`bookstore` namespace (PSA `enforce: restricted`).

The output blocks that come from steps 1 to 11 of the transcript came from a
lab run on a kind cluster on Kubernetes 1.37.0, under a cluster name other
than `bookstore`. Node names in them are the lab's and are kept verbatim, and
a scratch namespace stood in for `bookstore`. The blocks that come from steps
11a to 11i show the node name `bookstore-control-plane`, because that run's
cluster had it.

Steps 11a to 11i of the transcript ran later, from `labs/a-kubectl.sh`. They
ran on a new one-node kind cluster (Kubernetes 1.37.0, kubectl 1.37.2) on a
GitHub Actions runner with 4 vCPU and about 16 GiB of memory. The script
sets `KUBERC=off`, so no `~/.kube/kuberc` of the machine that runs it
changes the output. They use the scratch namespace `pa-kubectl`, and nothing
was downloaded: no krew and no plugin from an index. In step 11h the
control-plane container used 548.2 MiB, and the host's memory pressure
(PSI `some`, avg300) read 0.00. Three things did not
turn out as expected. KYAML does not rescue ambiguous YAML values in 1.37,
because the YAML printer already quotes them (step 11c). An alias named like
a built-in command, such as `get`, is ignored without a warning (step 11e).
And `kubectl plugin list` on a real `PATH` lists every plugin on it, so the
script cuts `PATH` to its own directory (step 11g).

> **The one rule that prevents the worst outage:** before *any* mutating
> command, confirm `kubectl config current-context`. Acting on the wrong
> cluster is the single most expensive everyday mistake
> ([00-foundations/07](../00-foundations/07-local-cluster-setup.md)).

---

## 1. Context & namespace (always set the namespace)

```sh
kubectl config get-contexts                       # list all contexts (* = current)
kubectl config current-context                    # which cluster/user am I on RIGHT NOW?
kubectl config use-context <NAME>                 # switch the active context
kubectl config set-context --current --namespace=<NS>   # default ns for THIS context
kubectl config view --minify                      # the effective config for the current context
```

Per-command overrides (do not rely on these for safety; set the context):

```sh
kubectl get pods -n <NS>                          # one-off namespace override
kubectl get pods -A                               # --all-namespaces
kubectl --context <CTX> -n <NS> get pods          # fully explicit (scripts/CI)
```

> **Discipline:** *always* either set the namespace on the context or pass
> `-n <NS>`. A command with no namespace silently targets `default`: a common
> "why is nothing there?" The Bookstore lives in `bookstore`, never `default`.
> `kubens`/`kubectx` (<https://github.com/ahmetb/kubectx>) are widely-used
> **third-party** helpers (not part of `kubectl`) for fast namespace/context
> switching; both are also krew plugins (`ctx` and `ns`, see [section
> 9](#9-your-own-kubectl-kuberc-plugins-krew)). A shell prompt that shows the
> context is the cheapest safeguard.

---

## 2. Imperative creation → manifest workflow

The guide's workflow: generate YAML imperatively, redirect to a file, edit, then
`apply` and keep in Git. `--dry-run=client -o yaml` is the bridge from "fast to
type" to "declarative and reviewable"
([00-foundations/06](../00-foundations/06-declarative-api-model.md)).

```sh
# The imperative -> manifest pattern (use this constantly):
kubectl create deployment catalog --image=bookstore/catalog:dev \
  --dry-run=client -o yaml > catalog-deploy.yaml      # generate, don't apply
$EDITOR catalog-deploy.yaml                            # add the baseline, probes, resources
kubectl apply -f catalog-deploy.yaml                   # declarative create/update
```

The generated file has no `securityContext`. Add the
[baseline](../01-core-workloads/01-pods.md#baseline) before you apply it to a
restricted namespace. Section 5 shows what a bare workload does there.

Generators for a workload or a namespace take `--dry-run=client -o yaml`.
Without that flag the object is created at once. A workload created this way
has no securityContext, so a restricted namespace refuses its Pods, and a
namespace gets no Pod Security labels. Use the flag every time, and add the
fields by hand before you apply:

```sh
kubectl run catalog --image=bookstore/catalog:dev --port=8080 --restart=Never --dry-run=client -o yaml   # a bare Pod
kubectl create deployment catalog --image=bookstore/catalog:dev --replicas=3 --dry-run=client -o yaml
# postgres:16, pinned by digest (01.01)
kubectl create job db-migrate --image=postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c \
  --dry-run=client -o yaml -- psql -h postgres -U bookstore -d bookstore -c 'SELECT 1'   # args after -- are argv (no shell)
kubectl create cronjob cleanup --image=postgres@sha256:1beaa3084eee2676f20a9cd9928f0bf2c5bf674f8e49f81017912183d377c61c \
  --schedule="0 3 * * *" --dry-run=client -o yaml \
  -- sh -c '/scripts/cleanup.sh'   # use sh -c for a path; bare 'cleanup.sh' would resolve via $PATH
kubectl create configmap catalog-config --from-literal=LOG_LEVEL=info \
  --from-file=app.properties
kubectl create secret generic db-credentials \
  --from-file=POSTGRES_PASSWORD=<PASSWORD-FILE>         # value read from a file; base64, NOT encryption
kubectl create secret generic regcred --type=kubernetes.io/dockerconfigjson \
  --from-file=.dockerconfigjson=<DOCKER-CONFIG-FILE>
kubectl create serviceaccount catalog-sa --dry-run=client -o yaml   # then set automountServiceAccountToken: false
kubectl create role catalog-config-reader --verb=get --resource=configmaps \
  --resource-name=catalog-config
kubectl create rolebinding catalog-config-reader-binding \
  --role=catalog-config-reader --serviceaccount=bookstore:catalog-sa
kubectl create quota bookstore-quota --hard=cpu=4,memory=8Gi,pods=20
kubectl create namespace bookstore --dry-run=client -o yaml   # then add the Pod Security labels of 01.01 step 1
kubectl create ingress bookstore --rule="bookstore.localdev.me/*=storefront:80"
```

Expose a workload as a Service:

```sh
kubectl expose deployment catalog --port=80 --target-port=8080 --name=catalog
kubectl expose deployment catalog --port=8080 --type=ClusterIP --dry-run=client -o yaml
```

In-place edits to running objects (fast for learning/incident response; in
production change the *source*, not the live object; see
[00-foundations/06](../00-foundations/06-declarative-api-model.md)):

```sh
kubectl set image deploy/catalog catalog=bookstore/catalog:dev -n bookstore
kubectl set env  deploy/catalog -n bookstore LOG_LEVEL=warn       # set an env var
kubectl set env  deploy/catalog -n bookstore LOG_LEVEL-           # trailing '-' DELETES it
kubectl set resources deploy/catalog -n bookstore \
  --requests=cpu=50m,memory=64Mi --limits=cpu=250m,memory=128Mi
kubectl set serviceaccount deploy/catalog catalog-sa -n bookstore
kubectl scale deploy/catalog --replicas=4 -n bookstore
kubectl scale deploy/catalog --replicas=4 --current-replicas=3 -n bookstore   # guarded
kubectl autoscale deploy/catalog --min=2 --max=10 --cpu=70% -n bookstore
kubectl label   pod <POD> tier=backend -n bookstore [--overwrite]
kubectl annotate deploy/catalog kubernetes.io/change-cause="bump to 1.4" -n bookstore
kubectl patch deploy/catalog -n bookstore --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/readyz"}]'
kubectl patch deploy/catalog -n bookstore --type=merge -p='{"spec":{"replicas":3}}'
```

Rollout management (Deployments/StatefulSets/DaemonSets):

```sh
kubectl rollout status     deploy/catalog -n bookstore         # wait for the rollout
kubectl rollout history    deploy/catalog -n bookstore         # revisions
kubectl rollout history    deploy/catalog -n bookstore --revision=3
kubectl rollout undo       deploy/catalog -n bookstore          # roll back one revision
kubectl rollout undo       deploy/catalog -n bookstore --to-revision=2
kubectl rollout restart    deploy/catalog -n bookstore          # re-roll (e.g. pick up a rotated Secret)
kubectl rollout pause      deploy/catalog -n bookstore          # batch several edits then resume
kubectl rollout resume     deploy/catalog -n bookstore
```

Schema discovery (authoritative, version-correct; reach for it constantly):

```sh
kubectl explain deploy.spec.template.spec.containers          # one level
kubectl explain deploy.spec --recursive                       # the whole subtree; cap it with --max-depth
kubectl explain pod.spec.securityContext --recursive          # what 'restricted' fields exist
kubectl api-resources                                         # every kind, its group, namespaced?
kubectl api-resources --namespaced=true -o wide               # verbs too
kubectl api-versions                                          # every served group/version
```

### explain --recursive, capped

`--recursive` prints every field under the type you name, so a deep type
gives a long answer. On kubectl 1.37.2 against Kubernetes 1.37.0, `kubectl
explain deploy.spec --recursive` printed 1,287 lines. Kubernetes 1.37 added
`--max-depth N` to cap the recursion (CHANGELOG-1.37, PR 138809). `-R`,
available since 1.36, is the short form of `--recursive`. `--max-depth`
needs `--recursive`.
Before 1.37, `--recursive` had no cap. Its help text, "Currently only 1
level deep", was stale (PR 138809). A client older than 1.37 rejects
`--max-depth` as an unknown flag.

```sh
for d in 1 2 3; do printf 'max-depth=%s: %s lines\n' "$d" "$(kubectl explain deploy.spec --recursive --max-depth=$d | wc -l)"; done
printf 'no cap: %s lines\n' "$(kubectl explain deploy.spec --recursive | wc -l)"
```

<!-- gate: output -->
```text
max-depth=1: 22 lines
max-depth=2: 29 lines
max-depth=3: 95 lines
no cap: 1287 lines
```

At depth 1 the output lists the direct fields of `securityContext` and
stops there. The lab run, with the description above the list left out:

```sh
kubectl explain pod.spec.securityContext -R --max-depth=1
```

<!-- gate: output -->
```text
# ...
FIELDS:
  appArmorProfile   <AppArmorProfile>
  fsGroup   <integer>
  fsGroupChangePolicy   <string>
  enum: Always, OnRootMismatch
  runAsGroup    <integer>
  runAsNonRoot  <boolean>
  runAsUser <integer>
  seLinuxChangePolicy   <string>
  seLinuxOptions    <SELinuxOptions>
  seccompProfile    <SeccompProfile>
  supplementalGroups    <[]integer>
  supplementalGroupsPolicy  <string>
  enum: Merge, Strict
  sysctls   <[]Sysctl>
  windowsOptions    <WindowsSecurityContextOptions>
```

A deliberate failure: `--max-depth` without `--recursive` is refused.

```sh
kubectl explain deploy.spec --max-depth=2; echo "exit $?"
```

<!-- gate: output -->
```text
error: --max-depth requires --recursive
exit 1
```

---

## 3. Inspect & observe

```sh
kubectl get pods -n <NS>                                  # list (STATUS, RESTARTS, AGE)
kubectl get pods -n <NS> -o wide                          # + node, Pod IP
kubectl get deploy,svc,pods -n <NS>                       # several kinds at once
kubectl get pod <POD> -n <NS> -o yaml                     # full spec AND controller-written status
kubectl get pod <POD> -n <NS> -o json
kubectl get pods -n <NS> -w                               # watch (stream changes)
kubectl get pods -n <NS> --watch-only                     # only subsequent changes
kubectl get pods -A --sort-by=.metadata.creationTimestamp # newest last
kubectl get pods -n <NS> --show-labels                    # all labels
kubectl get pods -n <NS> -L app -L version                # selected labels as columns
kubectl get pods -n <NS> -l app=catalog                   # equality selector
kubectl get pods -n <NS> -l 'app in (catalog,orders)'     # set-based selector
kubectl get pods -n <NS> -l 'app,!canary'                 # has 'app', NOT 'canary'
kubectl get pods -n <NS> --field-selector status.phase=Running
```

Custom output: jsonpath, custom-columns, go-template:

```sh
# jsonpath: pull exact fields (note the {} and quoting)
kubectl get pod <POD> -n <NS> -o jsonpath='{.spec.containers[0].image}{"\n"}'
kubectl get pods -n <NS> -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\n"}{end}'
kubectl get nodes -o jsonpath='{.items[*].status.addresses[?(@.type=="InternalIP")].address}'

# custom-columns: a tidy table
kubectl get pods -n <NS> \
  -o custom-columns='NAME:.metadata.name,IMAGE:.spec.containers[0].image,NODE:.spec.nodeName'

# go-template (when jsonpath is not enough)
kubectl get pods -n <NS> \
  -o go-template='{{range .items}}{{.metadata.name}}{{"\n"}}{{end}}'
```

`describe`, events, resource usage, raw endpoints:

```sh
kubectl describe pod <POD> -n <NS>                        # human view + the Events section
kubectl describe deploy/catalog -n <NS>
kubectl describe secret db-credentials -n <NS>            # key names and sizes, no values

# kubectl events (the modern command; richer than `get events`):
kubectl events -n <NS>                                    # namespace events
kubectl events -n <NS> --for pod/<POD>                    # events for ONE object
kubectl events -n <NS> --types=Warning                    # warnings only
kubectl events -n <NS> -w                                 # stream
kubectl get events -n <NS> --sort-by=.lastTimestamp       # older form, still valid

kubectl top pod -n <NS>                                   # live CPU/mem (needs metrics-server)
kubectl top pod -n <NS> --containers
kubectl top node

kubectl get --raw='/readyz?verbose'                       # API server health gates
kubectl get --raw='/livez?verbose'
kubectl get --raw='/metrics' | head                       # apiserver Prometheus metrics
kubectl cluster-info                                      # control-plane endpoints
kubectl get componentstatuses                             # legacy; prefer /readyz on modern clusters
```

> **Secret values stay off the screen.** `kubectl get secret -o yaml` and
> `-o json` print every value, base64 encoded. Base64 is an encoding, not
> encryption ([05.04](../05-security/04-secrets-and-cluster-hardening.md)), so
> that output is the secret itself. `describe` shows key names and sizes only.
> The lab run of `describe` below leaves out the namespace, labels and
> annotations lines:

<!-- gate: output -->
```text
Name:         db-credentials
# ...
Type:  Opaque

Data
====
POSTGRES_PASSWORD:  11 bytes
```

### The objects the next examples use

The next two subsections and section 9 run against a small Deployment `web`
and a ConfigMap `demo`, in a scratch namespace at Pod Security `restricted`.
In the commands, `$NS` is that namespace (`pa-kubectl` in the lab) and
`$work` is a temporary directory that holds the lab's own files. The `web`
Deployment carries the [baseline](../01-core-workloads/01-pods.md#baseline).
The ConfigMap holds values that a reader of YAML might misread, as strings
that look like a boolean, a number or an octal mode.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  labels: {app: web}
spec:
  replicas: 2
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      serviceAccountName: web-sa
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: web
          # busybox:1.36, pinned by digest (01.01)
          image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["/bin/sh", "-c", "sleep 3600"]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
```

Save it as `web.yaml`. The namespace, its ServiceAccount (which does not
mount a token) and the ConfigMap come from these commands:

```sh
kubectl create namespace "$NS"
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl create serviceaccount web-sa -n "$NS"
kubectl patch serviceaccount web-sa -n "$NS" -p '{"automountServiceAccountToken": false}'
kubectl create -n "$NS" -f web.yaml
kubectl create configmap demo -n "$NS" --from-literal=country=NO --from-literal=answer=yes --from-literal=version=1.10 --from-literal=mode=0755
```

### Custom columns and JSONPath, where they bite

"Custom output" above shows the basics. These are the cases that catch
people out. The commands run against the two Pods of `web`.

`custom-columns-file` reads its columns from a file. The first line holds
the headers and the second line holds one expression per column. The lab's
`pods.cols`:

```text
NAME                 PHASE         QOS               RUNASUSER                        READONLY
.metadata.name       .status.phase .status.qosClass  .spec.securityContext.runAsUser  .spec.containers[0].securityContext.readOnlyRootFilesystem
```

```sh
kubectl get pods -n "$NS" -l app=web -o custom-columns-file="$work/pods.cols" | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/'
```

<!-- gate: output -->
```text
NAME                  PHASE     QOS         RUNASUSER   READONLY
web-<hash>-<id>   Running   Burstable   65534       true
web-<hash>-<id>   Running   Burstable   65534       true
```

A filter can sit inside a column. Here `READY` is the status of the `Ready`
condition:

```sh
kubectl get pods -n "$NS" -l app=web -o custom-columns='QOS:.status.qosClass,READY:.status.conditions[?(@.type=="Ready")].status' --no-headers | sort | uniq -c
```

<!-- gate: output -->
```text
      2 Burstable   True
```

A label key with a dot needs a backslash before each dot, `\.`:

```sh
kubectl get nodes -o jsonpath='{.items[0].metadata.labels.kubernetes\.io/hostname}{"\n"}'
```

<!-- gate: output -->
```text
bookstore-control-plane
```

`jsonpath-as-json` prints JSON, not the plain text that `jsonpath` prints:

```sh
kubectl get deploy web -n "$NS" -o jsonpath-as-json='{.spec.template.spec.containers[*].securityContext.capabilities}'
```

<!-- gate: output -->
```text
[
    {
        "drop": [
            "ALL"
        ]
    }
]
```

A key that is missing prints nothing, and the command still exits 0. A
script that reads that empty string cannot tell a missing key from an empty
one:

```sh
kubectl get deploy web -n "$NS" -o jsonpath='{.spec.template.spec.nodeSelector.disktype}'; echo "exit $?"
```

<!-- gate: output -->
```text
exit 0
```

With `--allow-missing-template-keys=false` the same missing key is an error.
A deliberate failure, cut to its first line:

```sh
kubectl get deploy web -n "$NS" -o jsonpath='{.spec.template.spec.nodeSelector.disktype}' --allow-missing-template-keys=false 2>&1 | head -n 1
```

<!-- gate: output -->
```text
error: error executing jsonpath "{.spec.template.spec.nodeSelector.disktype}": Error executing template: nodeSelector is not found. Printing more information for debugging the template:
```

JSONPath has no regular expressions. A deliberate failure: the `=~` form
does not parse. For a pattern, pipe JSON to jq. Here jq counts the two
`web` Pods:

```sh
kubectl get pods -n "$NS" -o jsonpath='{.items[?(@.metadata.name=~/web/)].metadata.name}'; echo "exit $?"
kubectl get pods -n "$NS" -o json | jq -r '.items[] | select(.metadata.name | test("^web-")) | .metadata.name' | wc -l
```

<!-- gate: output -->
```text
error: error parsing jsonpath {.items[?(@.metadata.name=~/web/)].metadata.name}, unrecognized character in action: U+007E '~'
exit 1
2
```

### KYAML, a stricter output format

KYAML is an output format for kubectl. It was alpha in 1.34 and beta in
1.35, behind the `KUBECTL_KYAML` variable, and it is stable in 1.37
(KEP-5295). It is output only: `-o kyaml` builds the text in the client, and
the API server is not changed. Every KYAML document is valid YAML, so
kubectl reads it back.

A typical use is generating or pasting manifests where indentation can be
lost, such as `kubectl create --dry-run=client -o kyaml`. The key order is
not guaranteed to follow the order of the type (KEP-5295), so do not diff
KYAML against `-o yaml` output.

The rules: each document starts with `---`, every string value is
double-quoted, maps are written as `{}` and lists as `[]`, and every entry
ends with a comma. Because braces and brackets carry the structure,
indentation does not change the meaning.

The gain is uniformity, not a rescued value. The YAML printer of 1.37
already quotes the ambiguous values of the lab ConfigMap, as the YAML half
of the output below shows. KYAML quotes those and every other string too,
such as `name: "demo"`:

```sh
kubectl get configmap demo -n "$NS" -o yaml | sed -n '/^data:/,/^kind:/p'
kubectl get configmap demo -n "$NS" -o kyaml
```

<!-- gate: output -->
```text
data:
  answer: "yes"
  country: "NO"
  mode: "0755"
  version: "1.10"
kind: ConfigMap
---
{
  apiVersion: "v1",
  data: {
    answer: "yes",
    country: "NO",
    mode: "0755",
    version: "1.10",
  },
  kind: "ConfigMap",
  metadata: {
# ...
  },
}
```

The same Deployment in three formats. For this object KYAML is longer than
YAML and shorter than JSON. The second command shows the first 16 lines of
the KYAML:

```sh
for o in yaml json kyaml; do printf '%-5s %s lines\n' "$o" "$(kubectl get deploy web -n "$NS" -o $o | wc -l)"; done
kubectl get deploy web -n "$NS" -o kyaml | sed -n '1,16p'
```

<!-- gate: output -->
```text
yaml  91 lines
json  129 lines
kyaml 121 lines
---
{
  apiVersion: "apps/v1",
  kind: "Deployment",
  metadata: {
    annotations: {
      deployment.kubernetes.io/revision: "1",
    },
    creationTimestamp: "2026-12-16T15:48:06Z",
    generation: 1,
    labels: {
      app: "web",
    },
    name: "web",
    namespace: "pa-kubectl",
    resourceVersion: "645",
```

A KYAML file goes back to the API server. A server dry run accepts it and
writes nothing:

```sh
kubectl get configmap demo -n "$NS" -o kyaml | kubectl replace --dry-run=server -f -
```

<!-- gate: output -->
```text
configmap/demo replaced (server dry run)
```

The `KUBECTL_KYAML` variable of 1.34 to 1.36 no longer does anything.
Setting it to `false` leaves the output unchanged in 1.37:

```sh
KUBECTL_KYAML=false kubectl get configmap demo -n "$NS" -o kyaml | head -n 3
```

<!-- gate: output -->
```text
---
{
  apiVersion: "v1",
```

---

## 4. Debug: guide-consistent (distroless, PSA-`restricted`)

> **The reflex that fails in this codebase.** `catalog`, `orders`, and
> `payments-worker` are distroless `gcr.io/distroless/static:nonroot` images:
> **no shell, no `ps`, no `curl`**. `kubectl exec catalog -- sh` returns
> `exec: "sh": executable file not found`. The correct tool is
> **`kubectl debug`** with an ephemeral container. `postgres`/`redis`/`rabbitmq`
> are stock images and *do* have a shell; the Bookstore is mixed; know which
> ([08-day-2-operations/03](../08-day-2-operations/03-troubleshooting-playbook.md)).

Logs and the troubleshooting trident:

```sh
kubectl logs <POD> -n <NS>                                # stdout/stderr
kubectl logs <POD> -n <NS> -c <C>                         # a specific container
kubectl logs <POD> -n <NS> -f                             # follow
kubectl logs <POD> -n <NS> --previous                     # the PREVIOUS (crashed) container; CrashLoop
kubectl logs <POD> -n <NS> --since=15m                    # time-bounded
kubectl logs <POD> -n <NS> --tail=100 --timestamps
kubectl logs deploy/catalog -n <NS> --all-containers      # logs across a workload's pods
kubectl logs -n <NS> -l app=catalog --prefix              # by label, prefix each line with the pod
```

`kubectl debug`: ephemeral containers (the right primitive for distroless):

```sh
# (a) EPHEMERAL debug into a RUNNING distroless pod: inject a tooling
# container that SHARES the target's PROCESS + NETWORK namespaces. Name a Pod:
# resolve one pod of the workload first. --profile=restricted shapes the
# container so PSA admits it (runAsNonRoot, drop ALL, seccomp RuntimeDefault).
POD=$(kubectl get pod -n bookstore -l app=catalog \
  -o jsonpath='{.items[0].metadata.name}')
# busybox:1.36, pinned by digest (01.01)
kubectl debug -it -n bookstore pod/"$POD" \
  --image=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 \
  --target=catalog --profile=restricted -- sh
#   inside: wget -qO- localhost:8080/healthz ; nslookup postgres ; nc -z postgres 5432 ; ps
#   (the container stays in the Pod's spec, exited, until the Pod is deleted.
#    The Pod's own containers are untouched.)

# (b) Debug a COPY: change the image freely, and the live Pod is untouched.
# --copy-to makes a new Pod from the target:
kubectl debug -it -n bookstore pod/"$POD" --copy-to=catalog-dbg \
  --set-image=catalog=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 \
  --profile=restricted -- sh
kubectl delete pod catalog-dbg -n bookstore         # clean up the copy when done

# Node debugging: a pod in the node's host namespaces (hostNetwork, hostPID,
# hostIPC), with the node's filesystem at /host. Restricted refuses it.
# Use it only in a namespace the guide registers at privileged. Create and
# label that namespace first, as 05.02 does, and put its name in place of
# REGISTERED-NS.
kubectl debug node/<NODE> -n <REGISTERED-NS> -it --profile=sysadmin \
  --image=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
```

> **Why `--profile`, not a bare `--image`.** An ephemeral container joins the
> *target Pod's* namespace, so in `bookstore` it must itself satisfy PSA
> `restricted`. A bare `--image` gets the default `general` profile, which does
> not add the restricted fields, and PSA refuses the container. The profiles are
> `general` (the default), `baseline`, `restricted`, `netadmin` and `sysadmin`.
> Use `restricted` in `bookstore`.

The lab run used the `target` Pod from the baseline, with a busybox debugger and
no `--profile`. kubectl warns that the target runs as non-root, and the API
server then refuses the container. The warning and the refusal from that run:

<!-- gate: output -->
```text
Warning: Non-root user is configured for the entire target Pod, and some capabilities granted by debug profile may not work. Please consider using "--custom" with a custom profile that specifies "securityContext.runAsUser: 0".
Error from server (Forbidden): pods "target" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "debugger-rfxpr" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger-rfxpr" must set securityContext.capabilities.drop=["ALL"]; container "debugger-rfxpr" must not include "SYS_PTRACE" in securityContext.capabilities.add)
```

With `--profile=restricted` the container is admitted, with this
securityContext:

<!-- gate: output -->
```text
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}}
```

Its log shows it ran as the Pod's UID and listed the target's `sleep` as PID 1,
so the two share a process namespace:

<!-- gate: output -->
```text
65532
PID   USER     TIME  COMMAND
    1 65532     0:00 sleep 3600
   14 65532     0:00 ps
```

A node debugger is a privileged pod. In a restricted namespace the API server
refuses it, and names the host namespaces it asks for:
`host namespaces (hostNetwork=true, hostPID=true, hostIPC=true)`. The lab run:

<!-- gate: output -->
```text
Creating debugging pod node-debugger-sf-pilot-control-plane-sxs6m with container debugger on node sf-pilot-control-plane.
Error from server (Forbidden): pods "node-debugger-sf-pilot-control-plane-sxs6m" is forbidden: violates PodSecurity "restricted:latest": host namespaces (hostNetwork=true, hostPID=true, hostIPC=true), privileged (container "debugger" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "debugger" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "debugger" must set securityContext.capabilities.drop=["ALL"]), restricted volume types (volume "host-root" uses restricted volume type "hostPath"), runAsNonRoot != true (pod or container "debugger" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "debugger" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

Run node debugging only in a namespace the guide registers at privileged, with
its reason recorded in the exceptions registry
([00.08](../00-foundations/08-security-foundations.md)).
See [08.03](../08-day-2-operations/03-troubleshooting-playbook.md) for the
per-symptom debugging tree and [05.02](../05-security/02-pod-security.md) for
PSA.

Ad-hoc pod in the **`bookstore`** namespace. The namespace refuses a Pod without
the baseline. It runs as the `catalog-sa` ServiceAccount that the bootstrap in
section 8 creates, not as `default`. The fields are explained at the
[baseline](../01-core-workloads/01-pods.md#baseline). The output below is from a
run in a restricted scratch namespace:

```sh
kubectl run sa-peek -n bookstore --image=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 \
  --restart=Never -i --rm --pod-running-timeout=5m \
  --overrides='{"apiVersion":"v1","spec":{"serviceAccountName":"catalog-sa","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":65532,"runAsGroup":65532,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"sa-peek","image":"busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662","command":["sh","-c","echo restricted-compliant pod OK"],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}},"volumeMounts":[{"name":"tmp","mountPath":"/tmp"}]}],"volumes":[{"name":"tmp","emptyDir":{}}]}}'
#   NOTE: "apiVersion":"v1" is REQUIRED (kubectl needs the Pod wrapper to
#   merge the override). The "containers" override REPLACES the generated
#   container (it does not merge), so "name" AND "image" must be repeated
#   correctly. Preview the merged Pod with --dry-run=client -o yaml:
#     kubectl run sa-peek -n bookstore --restart=Never \
#       --image=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 \
#       --dry-run=client -o yaml --overrides='{...same JSON...}'
```

<!-- gate: output -->
```text
restricted-compliant pod OK
```

`exec`, `port-forward`, `cp`, `attach` (note: `exec ... sh` only works on
images that *have* a shell, not the distroless Go services):

```sh
kubectl exec -it -n <NS> <POD> -c <C> -- sh               # shell (stock images only)
kubectl exec -n <NS> <POD> -- env                         # one-shot command
kubectl exec -n bookstore statefulset/postgres -- psql -U bookstore -c '\dt'
kubectl port-forward -n <NS> pod/<POD> 8080:8080          # tunnel localhost:8080 -> pod:8080
kubectl port-forward -n <NS> svc/catalog 8080:80          # forward to a Service
kubectl cp <NS>/<POD>:/path/in/pod ./local               # copy out (needs tar in the image)
kubectl attach -it -n <NS> <POD>                          # attach to PID 1's stdio
```

---

## 5. Apply / diff / server-side apply

```sh
kubectl apply -f manifest.yaml                            # declarative create/update (3-way merge)
kubectl apply -f dir/                                     # a directory of manifests
kubectl apply -f https://example.com/manifest.yaml        # a URL (pin the URL; see note)
kubectl apply -k overlays/dev                             # render a kustomization, then apply
kubectl apply -f manifest.yaml --dry-run=client           # validates against the API server's schema; persists nothing; needs a cluster
kubectl apply -f manifest.yaml --dry-run=server           # run apiserver admission incl. PSA, NO persist
kubectl apply -f manifest.yaml --server-side --field-manager=ci   # Server-Side Apply (field ownership)
kubectl apply -f manifest.yaml --server-side --force-conflicts     # take ownership on conflict (use deliberately)
kubectl diff  -f manifest.yaml                            # what apply WOULD change (live vs desired)
kubectl diff  -k overlays/prod
kubectl replace -f manifest.yaml                          # full replace (object must exist)
kubectl replace --force -f manifest.yaml                  # delete + recreate (loses immutable-field history)
kubectl delete -f manifest.yaml                           # delete what a manifest declares
kubectl delete -k overlays/dev
kubectl kustomize overlays/prod                           # render only (no apply); built into kubectl
```

> **Server dry-run is the PSA proof.** `--dry-run=client` reads the schema from
> the API server, so it fails with no reachable cluster, and it does not run
> admission. `--dry-run=server` runs the full admission pipeline (including
> **Pod Security Admission**) without persisting. This is how the guide
> certifies every Bookstore workload is admitted under `enforce: restricted`
> ([05-security/02](../05-security/02-pod-security.md),
> [07-delivery/01](../07-delivery/01-packaging-helm.md)).
>
> A Deployment passes the server dry-run differently. Its Pods are checked when
> the ReplicaSet creates them. In a namespace that also sets `warn: restricted`,
> as `bookstore` does, a bare Deployment comes back with only a
> `Warning: would violate PodSecurity "restricted:latest"` line and is still
> created. An `enforce` label alone prints no such warning, so read the warnings
> and check the ReplicaSet either way. In the lab run, with `enforce`, `audit`
> and `warn` all set, the ReplicaSet stayed at zero Pods, and its events named
> the refusal:

<!-- gate: output -->
```text
NAME                     DESIRED   CURRENT   READY   AGE
bare-deploy-568895bc57   1         0         0       20s
# ...
LAST SEEN          TYPE      REASON         OBJECT                              MESSAGE
22s                Warning   FailedCreate   ReplicaSet/bare-deploy-568895bc57   Error creating: pods "bare-deploy-568895bc57-g6qfd" is forbidden: violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false (container "busybox" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container "busybox" must set securityContext.capabilities.drop=["ALL"]), runAsNonRoot != true (pod or container "busybox" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container "busybox" must set securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

> **Server-Side Apply (SSA).** Each field has a recorded *manager*
> (`metadata.managedFields`); the API server merges by field ownership and
> reports a **conflict** if two managers fight over the same field. This is what
> makes "Git owns most of the Deployment, an HPA owns `spec.replicas`" safe
> once the HPA owns the field; before that, a write by the HPA is not recorded
> and dropping the line resets it to 1
> ([who owns spec.replicas](../00-foundations/06-declarative-api-model.md#who-owns-specreplicas)).
> Prefer `--server-side` for GitOps/CI; resolve conflicts deliberately, not by
> reflexively adding `--force-conflicts`
> ([00-foundations/06](../00-foundations/06-declarative-api-model.md),
> [appendix C](C-yaml-and-api-conventions.md)).

> **Operator installs: pin, do not `latest`-URL.** The guide installs
> operators (Prometheus, KEDA, Kyverno, Gateway API, snapshotter, CNPG, Argo)
> with **pinned Helm charts** (`helm repo add … && helm install … --version <PINNED>`),
> *never* `kubectl apply -f https://…/releases/latest/download/<PINNED-FILE>.yaml`; that URL 404s the
> moment a new release ships
> ([08-day-2-operations/05](../08-day-2-operations/05-operators-and-crds.md),
> [07-delivery/01](../07-delivery/01-packaging-helm.md)).

---

## 6. RBAC & auth

```sh
kubectl auth whoami                                       # your identity (the authN result)
kubectl auth can-i create pods -n <NS>                    # your authZ (SubjectAccessReview)
kubectl auth can-i --list -n <NS>                         # everything YOU can do here
kubectl auth can-i delete clusterroles                    # almost certainly: no
kubectl auth can-i get configmap/catalog-config -n bookstore \
  --as=system:serviceaccount:bookstore:catalog-sa         # audit a workload's SA
kubectl auth can-i --list -n bookstore \
  --as=system:serviceaccount:bookstore:orders-sa          # what can this SA do? (~nothing, by design)
kubectl auth can-i get secrets -n <NS> --as=alice --as-group=dev   # impersonate user+group
kubectl create token catalog-sa -n bookstore              # mint a short-lived SA token; it prints the bearer token
kubectl create token catalog-sa -n bookstore --duration=10m --audience=api
kubectl get sa,role,rolebinding,clusterrole,clusterrolebinding -n <NS>
kubectl describe clusterrole view                         # inspect a built-in role
kubectl get namespace bookstore -L pod-security.kubernetes.io/enforce -L pod-security.kubernetes.io/warn   # PSA levels in force
kubectl get pods -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,HOSTNET:.spec.hostNetwork,SA:.spec.serviceAccountName'   # hostNetwork and ServiceAccount, cluster-wide
```

Without a binding, the answer for a ServiceAccount is `no`, and the exit status
is 1, so a script can branch on it. The lab run used a ServiceAccount with no
binding:

<!-- gate: output -->
```text
no
```

> `--as`/`--as-group` is **impersonation**, itself an RBAC-gated power
> (`impersonate` verb), the canonical way to audit another identity without its
> credentials. `kubectl auth can-i` asks the *real* authorizer, so it is the
> authoritative answer ([05-security/01](../05-security/01-authn-authz-rbac.md)).

---

## 7. Cleanup, labels & selectors

```sh
kubectl delete pod <POD> -n <NS>
kubectl delete pod <POD> -n <NS> --grace-period=0 --force  # last resort (skips graceful shutdown)
kubectl delete pods -n <NS> -l app=catalog                 # by selector
kubectl delete deploy,svc -n <NS> -l app.kubernetes.io/part-of=bookstore
kubectl delete pods --all -n <NS>
kubectl delete namespace <NS>                              # deletes EVERYTHING in it (incl. PVCs)
kubectl delete -f manifest.yaml --wait=true                # block until gone (finalizers)
kubectl get pods -n <NS> -l app=catalog -o name | xargs -r kubectl delete -n <NS>
kubectl label  pods -n <NS> -l app=catalog tier=backend --overwrite
kubectl label  pod <POD> -n <NS> tier-                     # trailing '-' REMOVES the label
```

> A `kubectl delete namespace bookstore` (or deleting a packaging tree that
> templates the Namespace) **destroys the postgres PVC and its data**. In
> production keep the namespace/PVCs out of the release's ownership
> ([07-delivery/01](../07-delivery/01-packaging-helm.md),
> [08-day-2-operations/02](../08-day-2-operations/02-backup-and-dr.md)).

---

## 8. The Bookstore bootstrap order (the standing invariant)

Every flow that brings up `catalog`/`orders` must respect this order, or you get
schema-missing `CrashLoopBackOff` and a `kubectl wait` timeout
([09-end-to-end-bookstore/01](../09-end-to-end-bookstore/01-bookstore-end-to-end.md),
[05-security/01](../05-security/01-authn-authz-rbac.md)):

```sh
# from the repo root (full-guide/)
kubectl apply -f examples/bookstore/raw-manifests/00-namespace.yaml          # ns + PSA restricted labels
kubectl apply -f examples/bookstore/raw-manifests/05-serviceaccounts-rbac.yaml
kubectl apply -f examples/bookstore/raw-manifests/15-catalog-config.yaml     # config
kubectl apply -f examples/bookstore/raw-manifests/16-db-credentials.yaml     # secret (demo-only)
kubectl apply -f examples/bookstore/raw-manifests/35-priorityclasses.yaml    # cluster-scoped
# ... workloads (10-/11-/14-/19-/20-/40-/12-/13-) ...
kubectl apply -f examples/bookstore/raw-manifests/21-db-migrate-job.yaml
kubectl wait --for=condition=complete job/db-migrate -n bookstore --timeout=180s   # MUST complete first
kubectl wait --for=condition=available deploy --all -n bookstore --timeout=300s
```

`kubectl wait` is the generic gate primitive used throughout:

```sh
kubectl wait --for=condition=complete   job/db-migrate -n bookstore --timeout=180s
kubectl wait --for=condition=available  deploy --all   -n bookstore --timeout=300s
kubectl wait --for=condition=Ready      pod -l app=catalog -n bookstore --timeout=120s
kubectl wait --for=delete               pod/postgres-0 -n bookstore --timeout=120s
kubectl wait --for=jsonpath='{.status.phase}'=Running pod/<POD> -n <NS>
kubectl rollout status statefulset/postgres -n bookstore        # StatefulSet readiness gate
```

---

## 9. Your own kubectl: kuberc, plugins, krew

kubectl can be shaped in three ways. A kuberc file sets aliases and defaults.
A credential-plugin policy limits which kubeconfig `exec` programs may run. An
executable named `kubectl-<name>` on `PATH` adds a command. Krew is the plugin
manager that lists third-party plugins. The lab for this section kept its
kuberc files and plugins in a temporary directory and set `KUBERC=off` for
every command that needs no kuberc file, so a kuberc of yours cannot change
what it printed. It installed no krew plugin. It used the `web` Deployment and
the `demo` ConfigMap of section 3.

### kuberc: aliases and defaults

kuberc is a preferences file. It was Beta from 1.34 and is Stable in 1.38,
with the API `kubectl.config.k8s.io/v1`. 1.38 still reads `v1alpha1` and
`v1beta1` files, and both versions are deprecated
([1.38 release post](https://kubernetes.io/blog/2026/12/16/kubernetes-v1-38-release/),
2026-12-16). This section was run on 1.37, where the file uses `v1beta1`, so
check your version before you copy it. The
default file is `~/.kube/kuberc`. `--kuberc` or the `KUBERC` variable picks
another file, and `KUBERC=off` turns the file off. The flag and
`KUBERC=off` cannot be used together: kubectl stops with "mutually
exclusive". `kubectl kuberc set` writes the file and `kubectl kuberc view`
prints it.

The lab wrote the two header lines of a new file with `printf`, then set an
alias and a default. The alias `podsx` runs `get pods` with wide output in
the scratch namespace. The default makes every `kubectl delete` ask first:

```sh
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\n' > "$work/kuberc"
export KUBERC="$work/kuberc"
kubectl kuberc set --section aliases --name podsx --command get --prependarg pods --option output=wide --option namespace="$NS" | sed "s#$work#<tmp>#"
kubectl kuberc set --section defaults --command delete --option interactive=true | sed "s#$work#<tmp>#"
kubectl kuberc view
```

<!-- gate: output -->
```text
Updated <tmp>/kuberc
Updated <tmp>/kuberc
aliases:
- command: get
  name: podsx
  options:
  - default: wide
    name: output
  - default: pa-kubectl
    name: namespace
  prependArgs:
  - pods
apiVersion: kubectl.config.k8s.io/v1beta1
defaults:
- command: delete
  options:
  - default: "true"
    name: interactive
kind: Preference
```

`export` lasts for the shell, so run `unset KUBERC` when you finish. The
alias runs `get pods` with the options stored in the file. A flag you type
overrides a default: the second command below passes `-o name`, and the
output changes from the table to names. The `awk` keeps four columns so the
table fits the page.

```sh
export KUBERC="$work/kuberc"
kubectl podsx | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/' | awk '{print $1, $2, $3, $7}'
kubectl podsx -o name | sed -E 's/web-[a-z0-9]+-[a-z0-9]+/web-<hash>-<id>/'
```

<!-- gate: output -->
```text
NAME READY STATUS NODE
web-<hash>-<id> 1/1 Running bookstore-control-plane
web-<hash>-<id> 1/1 Running bookstore-control-plane
pod/web-<hash>-<id>
pod/web-<hash>-<id>
```

The `delete` default is a safety net. Answering `n` cancels the delete, and
the ConfigMap is still there afterwards:

```sh
export KUBERC="$work/kuberc"
echo n | kubectl delete configmap demo -n "$NS"
kubectl get configmap demo -n "$NS" -o name
```

<!-- gate: output -->
```text
You are about to delete the following 1 resource(s):
configmap/demo
Do you want to continue? (y/N): deletion is cancelled
configmap/demo
```

With `KUBERC=off` the alias is an unknown command, which is the way to rule
out kuberc when a command behaves oddly. A deliberate failure:

```sh
KUBERC=off kubectl podsx; echo "exit $?"
```

<!-- gate: output -->
```text
error: unknown command "podsx" for "kubectl"
exit 1
```

kuberc applies to every kubectl run, scripts and CI included. The
interactive-delete default above would make a script's `kubectl delete`
prompt and cancel, and a default `-o wide` would change what a parser
reads. Set `KUBERC=off` (or point `KUBERC` at a file the pipeline owns) in
scripts and pipelines, and pass flags explicitly there.

A built-in command beats an alias with the same name, and nothing warns
you. The lab's second file holds an alias named `get` that runs `describe`.
The command still ran `get`:

```sh
printf 'apiVersion: kubectl.config.k8s.io/v1beta1\nkind: Preference\naliases:\n- name: get\n  command: describe\n' > "$work/kuberc-shadow"
KUBERC="$work/kuberc-shadow" kubectl get namespace "$NS" -o name; echo "exit $?"
```

<!-- gate: output -->
```text
namespace/pa-kubectl
exit 0
```

### kuberc: which credential plugins may run

A kubeconfig `exec` entry runs a program on your machine to get
credentials, and the program runs as you. A kubeconfig you did not write can
name any program there. The `credentialPluginPolicy` in kuberc decides which
programs may run. The values are `AllowAll`, `DenyAll` and `Allowlist`, and
an empty policy means `AllowAll`. An `Allowlist` takes entries by `command`.
Write `command`, not `name`: `name` has been deprecated since 1.36, and the
`v1` API that 1.38 brought with stable kuberc does not have it.
The policy was Beta from 1.35, and 1.38 made kuberc Stable. The oidc-login entry in
[05.06](../05-security/06-control-plane-and-node-hardening.md) is an `exec`
entry of this kind.

An entry can be a basename or a full path, and the two match differently.
A basename entry allows a plugin when it equals the kubeconfig's `command`
exactly, or when both resolve to the same full path. A full-path entry
allows a plugin when it equals the kubeconfig's `command` exactly, or when
the plugin's `command`, resolved to a full path, equals the entry. Symlinks
and shell globs are never resolved ([kuberc reference,
`command`](https://kubernetes.io/docs/reference/kubectl/kuberc/)). So if
`/usr/local/bin/my-binary` is a link to `/opt/tool/real`, an entry for the
link allows a kubeconfig that says `/usr/local/bin/my-binary`. It does not
allow one that says `/opt/tool/real`, which needs its own entry. The
05.06 kubelogin entry has `command: kubectl`, so its allowlist line is
`command=kubectl`.

The lab made three kuberc files with `kubectl kuberc set`: one with
`DenyAll`, one with an `Allowlist` that names `cloud-credential-helper`, and
one with an `Allowlist` that names `false`:

```sh
KUBERC="$work/kuberc-deny" kubectl kuberc set --section credentialplugin --policy DenyAll | sed "s#$work#<tmp>#"
KUBERC="$work/kuberc-allow" kubectl kuberc set --section credentialplugin --policy Allowlist --allowlist-entry command=cloud-credential-helper | sed "s#$work#<tmp>#"
KUBERC="$work/kuberc-allow-false" kubectl kuberc set --section credentialplugin --policy Allowlist --allowlist-entry command=false | sed "s#$work#<tmp>#"
```

<!-- gate: output -->
```text
Updated <tmp>/kuberc-deny
Updated <tmp>/kuberc-allow
Updated <tmp>/kuberc-allow-false
```

The lab kubeconfig names the program `false`, which exits 1, and a server
address that does not resolve. Only the `users` entry matters here:

```yaml
users:
  - name: helper
    user:
      exec:
        apiVersion: client.authentication.k8s.io/v1
        command: "false"
        interactiveMode: Never
```

Each line below is the last line of `kubectl version` under one policy. The
last line shows that the policy let `false` run. It failed because `false`
fails, not because of the policy:

```sh
export KUBECONFIG="$work/exec-kubeconfig"
echo "no kuberc:       $(kubectl version 2>&1 | tail -n 1)"
echo "DenyAll:         $(KUBERC="$work/kuberc-deny" kubectl version 2>&1 | tail -n 1)"
echo "Allowlist, no:   $(KUBERC="$work/kuberc-allow" kubectl version 2>&1 | tail -n 1)"
echo "Allowlist, yes:  $(KUBERC="$work/kuberc-allow-false" kubectl version 2>&1 | tail -n 1)"
```

<!-- gate: output -->
```text
no kuberc:       Unable to connect to the server: getting credentials: exec: executable false failed with exit code 1
DenyAll:         Unable to connect to the server: getting credentials: plugin "false" not allowed: policy set to "DenyAll"
Allowlist, no:   Unable to connect to the server: getting credentials: plugin path "/usr/bin/false" is not permitted by the credential plugin allowlist
Allowlist, yes:  Unable to connect to the server: getting credentials: exec: executable false failed with exit code 1
```

The `Allowlist, no` line shows how matching works. The entry
`cloud-credential-helper` does not match the kubeconfig's `false`, and the
message names the path kubectl resolved for it, `/usr/bin/false`. A basename
entry that equals the command, as `command=false` does, lets it run.

### Plugins are executables on PATH

A plugin is an executable named `kubectl-<name>` anywhere on `PATH`. A dash
in the command becomes an underscore in the file name, so `kubectl
whoami-ns` runs `kubectl-whoami_ns`. `kubectl plugin list` shows what it
found, in `PATH` order, and warns about problems. A plugin cannot replace a
built-in command. A plugin runs as you, with your kubeconfig.

The lab wrote three plugins into one directory. `kubectl-whoami_ns` reports
what a plugin inherits from the kubectl that started it. `kubectl-version`
only prints "never runs", and `kubectl-noexec` has no execute bit. The lab
also linked the real `kubectl` into that directory so the plugin can call
it. The plugin:

```sh
#!/bin/sh
# prints what a plugin inherits from the kubectl that started it
echo "context:    $(kubectl config current-context | sed 's/^kind-.*/kind-<lab cluster>/')"
echo "KUBECONFIG: $([ -n "$KUBECONFIG" ] && echo inherited || echo unset)"
echo "pods in $1: $(kubectl get pods -n "$1" --no-headers | wc -l)"
```

The lab cut `PATH` down to its own directory and the system directories.
On a real `PATH` the list would also show every other `kubectl-` plugin you
have. The list warns about both odd files and exits 1:

```sh
export PATH="$work/bin:/usr/bin:/bin"
kubectl plugin list 2>&1 | sed "s#$work#<tmp>#"; echo "exit ${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
The following compatible plugins are available:

<tmp>/bin/kubectl-noexec
  - warning: <tmp>/bin/kubectl-noexec identified as a kubectl plugin, but it is not executable
<tmp>/bin/kubectl-version
  - warning: kubectl-version overwrites existing command: "kubectl version"
<tmp>/bin/kubectl-whoami_ns
error: 2 plugin warnings were found
exit 1
```

Running the plugin shows that it inherited the kubeconfig. `kubectl version`
still ran the built-in command, not the `kubectl-version` plugin:

```sh
export PATH="$work/bin:/usr/bin:/bin"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"  # a plugin inherits the environment
kubectl whoami-ns "$NS"
kubectl version --client | head -n 1
```

<!-- gate: output -->
```text
context:    kind-<lab cluster>
KUBECONFIG: inherited
pods in pa-kubectl: 2
Client Version: v1.37.2
```

### krew plugins worth having

Krew is the plugin manager that SIG CLI maintains. `kubectl krew install`
downloads a plugin and checks the integrity of the download. The table
lists plugins from the krew index as it stood on 2026-12-16, with the
version in each manifest. The lab installed none of them, so every row is
cited from the index manifest and the repository, not run.

| Plugin | What it does | Repository | Last release | Last commit on the default branch |
|---|---|---|---|---|
| `tree` v0.6.0 | Shows object hierarchies through `ownerReferences` | `ahmetb/kubectl-tree` | v0.6.0, 2026-03-24 | 2026-12-14 |
| `neat` v2.0.4 | Removes clutter from manifests | `itaysk/kubectl-neat` | v2.0.4, 2024-07-12 | 2025-08-08 |
| `stern` v1.35.0 | Tails logs from many Pods and containers | `stern/stern` | v1.35.0, 2026-10-22 | 2026-12-14 |
| `ctx`, `ns` v0.11.0 | Switches contexts and namespaces (kubectx) | `ahmetb/kubectx` | v0.11.0, 2026-03-27 | 2026-07-26 |
| `df-pv` v0.5.0 | Shows disk usage, like `df`, for PersistentVolumes | `yashbhutwala/kubectl-df-pv` | v0.5.0, 2026-08-13 | 2026-08-13 |
| `who-can` v0.4.0 | Shows which subjects have RBAC permissions for a verb on a resource | `aquasecurity/kubectl-who-can` | v0.4.0, 2022-02-15 | 2022-02-15 |
| `resource-capacity` v0.8.0 | Gives an overview of resource requests, limits and utilization | `robscott/kube-capacity` | v0.8.0, 2024-02-21 | 2025-08-18 |

The dates come from the GitHub API on 2026-12-16. A repository's "last push"
is a weak signal, because it counts pushes to any branch, so the table gives
the last release and the last commit on the default branch instead.

The Kubernetes plugin page says plugins from the krew index "are not
audited for security", and that you run them "at your own risk". Krew
checks the download, not the code. Read the manifest in the index for the
version you install and the source of that version before you run it.
`who-can` has had no commit on its default branch since 2022-02-15, the date
of the v0.4.0 release that the krew manifest installs. That does not mean it
is broken, so test it on a cluster you can spare before you rely on it.

The commands below are the ones to start with. They are not run, like the
table. Install krew first, from its own page
(https://krew.sigs.k8s.io/docs/user-guide/setup/install/):

```sh
# not run: krew and its plugins were not installed in the lab
kubectl krew update                          # refresh the index
kubectl krew install tree neat stern         # install three plugins
kubectl krew list                            # what is installed
kubectl krew info <name>                     # manifest, version, caveats
kubectl krew upgrade                         # upgrade every installed plugin
kubectl krew uninstall <name>                # remove one
kubectl tree deploy web -n <NS>              # owners and children
kubectl get deploy web -n <NS> -o yaml | kubectl neat   # less clutter
kubectl stern web -n <NS>                    # tail every Pod whose name matches
```

**Cited, not run.** Krew itself and every krew plugin install: the lab
installed none, and the table and the commands above come from the index
manifests, the repositories and the krew documentation. k9s, writing a Go
plugin with cli-runtime, and a private krew index are outside this section. A
shell plugin is the only plugin the lab ran. kuberc at 1.38 is also cited: the
lab ran 1.37, where kuberc is Beta, and no lab run here uses the `v1` API.

---

## Which chapter teaches this

Every command area maps back to the chapter that explains *why* it works that
way. Read the chapter; keep this page for the syntax.

| Command area | Chapter that teaches it |
|---|---|
| Contexts, kubeconfig, the everyday verbs, `kubectl` as a REST client | [00-foundations/07: Local cluster setup](../00-foundations/07-local-cluster-setup.md) |
| The declarative model, `apply` 3-way merge, **SSA**, `explain`, `diff`, labels/selectors | [00-foundations/06: The declarative API model](../00-foundations/06-declarative-api-model.md) |
| The API server pipeline (authN/authZ/admission) behind these calls | [00-foundations/04: Control plane deep dive](../00-foundations/04-control-plane-deep-dive.md) |
| Pods, `kubectl run`, multi-container | [01-core-workloads/01: Pods](../01-core-workloads/01-pods.md) |
| Probes, lifecycle, `--previous`, readiness vs Endpoints | [01-core-workloads/02: Health and lifecycle](../01-core-workloads/02-health-and-lifecycle.md) |
| `set resources`, requests/limits, QoS, OOM | [01-core-workloads/03: Resources and QoS](../01-core-workloads/03-resources-and-qos.md) |
| `create deployment`, `scale`, `rollout *`, `set image` | [01-core-workloads/04: ReplicaSets and Deployments](../01-core-workloads/04-replicasets-and-deployments.md) |
| StatefulSet `rollout status`, ordinals | [01-core-workloads/05: StatefulSets](../01-core-workloads/05-statefulsets.md) |
| `create job`/`cronjob`, `wait --for=condition=complete` | [01-core-workloads/07: Jobs and CronJobs](../01-core-workloads/07-jobs-and-cronjobs.md) |
| `expose`, Services, Endpoints | [02-networking/02: Services](../02-networking/02-services.md) |
| DNS lookups from a debug container | [02-networking/03: DNS and service discovery](../02-networking/03-dns-and-discovery.md) |
| `create ingress` | [02-networking/04: Ingress](../02-networking/04-ingress.md) |
| NetworkPolicy diagnosis (`nc`/`nslookup` from `kubectl debug`) | [02-networking/06: Network policies](../02-networking/06-network-policies.md) |
| `create configmap`, `set env` | [03-config-and-storage/01: ConfigMaps](../03-config-and-storage/01-configmaps.md) |
| `create secret`, `describe secret`, why it is base64 not encryption, `create token` | [03-config-and-storage/02: Secrets](../03-config-and-storage/02-secrets.md), [05.04](../05-security/04-secrets-and-cluster-hardening.md) |
| PVC/StorageClass inspection | [03-config-and-storage/04: Persistent storage](../03-config-and-storage/04-persistent-storage.md) |
| Affinity/taint/topology fields (via `explain`/`describe node`) | [04-scheduling/02: Affinity, taints, topology](../04-scheduling/02-affinity-taints-topology.md) |
| PriorityClass, preemption, `Evicted` | [04-scheduling/03: Priority and preemption](../04-scheduling/03-priority-and-preemption.md) |
| `auth whoami/can-i`, `create token`, RBAC objects, `--as` | [05-security/01: Authn, authz, RBAC](../05-security/01-authn-authz-rbac.md) |
| **PSA `restricted`**, `--dry-run=server` as the PSA proof, restricted `--overrides`/`--profile` | [05-security/02: Pod security](../05-security/02-pod-security.md) |
| Image digests, `kubectl debug` & distroless rationale | [05-security/03: Supply chain](../05-security/03-supply-chain.md) |
| `top pod/node`, `get --raw /metrics` | [06-production-readiness/01: Observability: metrics](../06-production-readiness/01-observability-metrics.md) |
| `logs` patterns, `--since`, `-l --prefix` | [06-production-readiness/02: Logging](../06-production-readiness/02-logging.md) |
| `autoscale`, HPA inspection | [06-production-readiness/04: Autoscaling](../06-production-readiness/04-autoscaling.md) |
| PodDisruptionBudget, drain interaction | [06-production-readiness/05: Reliability and disruptions](../06-production-readiness/05-reliability-and-disruptions.md) |
| Helm-pinned operator installs, `--dry-run=server` cert | [07-delivery/01: Packaging with Helm](../07-delivery/01-packaging-helm.md) |
| `apply -k`, `kustomize`, `diff -k` | [07-delivery/02: Packaging with Kustomize](../07-delivery/02-packaging-kustomize.md) |
| `cordon`/`drain`/`uncordon`, version skew | [08-day-2-operations/01: Cluster lifecycle](../08-day-2-operations/01-cluster-lifecycle.md) |
| **`kubectl debug` (distroless, `--profile=restricted`)**, the per-symptom tree | [08-day-2-operations/03: Troubleshooting playbook](../08-day-2-operations/03-troubleshooting-playbook.md) |
| `debug node` (host namespaces) and the exceptions a debug namespace needs | Part [05.06](../05-security/06-control-plane-and-node-hardening.md), node hardening; [00.08](../00-foundations/08-security-foundations.md), the exceptions registry |
| Namespaces, ResourceQuota, `create quota` | [08-day-2-operations/04: Multi-tenancy and namespaces](../08-day-2-operations/04-multi-tenancy-and-namespaces.md) |
| CRDs/operators, `api-resources` for CRD discovery | [08-day-2-operations/05: Operators and CRDs](../08-day-2-operations/05-operators-and-crds.md) |
| Work on the node itself: `crictl`, the kubelet's config and drop-ins, cgroup files, static Pods, the eviction API and etcd snapshots | [Part 19](../19-running-kubernetes-yourself/README.md), starting with [19.03](../19-running-kubernetes-yourself/03-pod-start-path-and-node-debugging.md) |
| The full bootstrap order & `kubectl wait` gating | [09-end-to-end-bookstore/01: Bookstore end-to-end](../09-end-to-end-bookstore/01-bookstore-end-to-end.md) |
| `-o kyaml`, `explain --recursive --max-depth` | This appendix, [section 2](#2-imperative-creation-manifest-workflow) and [section 3](#3-inspect-observe) |
| `kuberc` (aliases, defaults, `KUBERC`), `kubectl plugin`, krew | This appendix, [section 9](#9-your-own-kubectl-kuberc-plugins-krew) |
| The `exec` entry for kubelogin, and a note that krew plugins are not audited | [05.06](../05-security/06-control-plane-and-node-hardening.md) |
| `credentialPluginPolicy`, krew audit | This appendix, [section 9](#9-your-own-kubectl-kuberc-plugins-krew) |

Node lifecycle (drain/cordon) and `crictl` (data-plane peek inside a kind node):

```sh
kubectl cordon   <NODE>                                   # mark unschedulable
kubectl drain    <NODE> --ignore-daemonsets --delete-emptydir-data   # evict (respects PDBs)
kubectl uncordon <NODE>                                    # back into rotation
kubectl get nodes -o wide ; kubectl describe node <NODE>   # capacity, conditions, taints
docker exec -it bookstore-control-plane crictl ps          # kind node: running containers
docker exec -it bookstore-control-plane crictl pods        # kind node: pod sandboxes
```

See also: [Appendix B: Glossary](B-glossary.md) for any term above,
[Appendix C: YAML & API conventions](C-yaml-and-api-conventions.md) for the
`apply`/SSA/jsonpath/deprecation details, and [Appendix E: Learning
paths](E-learning-paths.md) for where these commands appear in a study order.
Section 9 covers kuberc, plugins and krew.
