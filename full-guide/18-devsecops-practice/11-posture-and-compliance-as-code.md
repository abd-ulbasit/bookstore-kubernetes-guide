# Posture and compliance as code

> A benchmark scan that fails a build, policy reports kept as evidence, and
> a recurring bundle mapped to SOC 2 and SSDF. The lab gates a build on
> kube-bench's exit code with dated accepted failures, reads five scanners
> control by control, signs a bundle that an auditor can verify by digest,
> and tests a cardholder-data segmentation matrix for PCI DSS and HIPAA.

**Estimated time:** ~45 min read · ~20 min hands-on (the lab ran 208 s, the
scoping lab 204 s)

**Tier:** A, on a kind cluster that a GitHub Actions runner creates. Run
the lab only against a cluster you own.

**Prerequisites:**

- [05.06](../05-security/06-control-plane-and-node-hardening.md): kube-bench
  v0.16.0, pinned to `cis-1.12`, run once on the lab node.
- [05.07](../05-security/07-admission-control-and-policy-as-code.md): Kyverno
  and policy reports.
- [05.09](../05-security/09-running-security-on-a-platform-team.md): the
  control map.
- [05.03](../05-security/03-supply-chain.md): the cosign and registry recipe.
- [02.06](../02-networking/06-network-policies.md): NetworkPolicy on kind,
  which the scoping matrix in Part 3a uses.

**You'll know after this:**

- gate a build on kube-bench's exit code, with accepted failures that carry
  a date and fail the gate when it passes
- read kubescape, `trivy k8s`, the Trivy Operator and Prowler control by
  control, and say what each one cannot see
- carry control IDs on policies, so that policy reports become evidence
- build an evidence bundle that is retained and verified by digest, and say
  what a matching checksum does not prove
- add SOC 2 and SSDF columns to a control map, and name the row that has no
  evidence
- write a scope label on a namespace, and a policy that refuses a Pod without
  it
- run a segmentation matrix, and say what it does and does not satisfy

<!-- tags: security, compliance, devsecops, kube-bench, cis-benchmark, policy-reports, evidence, soc2, ssdf, pci-dss, hipaa, network-segmentation -->

## Why this exists

[05.06](../05-security/06-control-plane-and-node-hardening.md) ran kube-bench
once on the lab's control-plane node. The capstone in
[05.10](../05-security/10-capstone-attack-and-harden-the-bookstore.md) took
that run and recorded it in an evidence table. The table was right on the day
it was written. It says nothing about the day after.

A scan nobody repeats is a photograph. An auditor does not only ask whether a
control passed. They ask to see March: the scan that ran in March, the result
it gave, who accepted each failure and until when, and proof that the file
in the folder is the file that was produced in March. A result that cannot
answer those questions is not evidence yet.

This chapter closes that gap: the repeat, the record and the mapping. It
turns the one-off run into a recurring one. Each run is a gate in the
pipeline. Each report is kept under a digest. Each bundle is signed and
attested, so a reviewer can check it later from the files and the public key
alone.

## Mental model

Two kinds of component sit in the loop.

- **Producers** look at the system and write down what they saw. The scanners
  (kube-bench, Kubescape, Trivy, Prowler) and the policy reports that Kyverno
  writes are producers. Each says what was true at a moment.
- **Enforcers** act on what was found. An admission rule refuses a Pod. A
  pipeline gate fails a build. Each decides what happens next.

A producer's output becomes evidence only when four things hold:

- it runs again on a schedule or on each change, so there is a series and
  not one point
- it is stored by digest, so the bytes that were reviewed are the bytes that
  are kept
- it is tied to a control ID, so a reader can tell which requirement it
  answers
- someone else can re-check it from the files, the signature and the
  checksums

An enforcer is not evidence by itself. A gate that passed is a producer too.
Its result counts once it is kept with the rest of the bundle.

## Threats and controls

Each threat below is a way the posture stops being true while the tools keep
reporting green. The step numbers are the numbered steps of the lab
transcript, which the hands-on below quotes.

| Threat | Control this chapter teaches | Where it goes deeper |
|---|---|---|
| Drift on a node file goes unnoticed | A benchmark run on each change; a new FAIL fails the gate (step 7) | [05.06](../05-security/06-control-plane-and-node-hardening.md) |
| An accepted failure never expires | A dated acceptance; the gate fails once the date passes (step 9) | [05.09](../05-security/09-running-security-on-a-platform-team.md), exceptions with an expiry |
| A scanner shows green because it never looked | Count MANUAL, skipped and unevaluated controls as gaps (steps 12, 23, 26) | [05.08](../05-security/08-audit-detection-and-incident-response.md), the operator |
| Evidence is edited after the fact | Checksums, a digest, a signature and an attestation (steps 41, 43) | [05.03](../05-security/03-supply-chain.md), signing |
| Evidence is deleted too early or kept forever | A retain-until date and a sweep (step 40) | [14.05](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md), [14.14](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) |
| The compliance tool is over-privileged | Ask the API server what its ServiceAccount may do (step 18) | [05.01](../05-security/01-authn-authz-rbac.md) |
| A system outside the declared scope can reach the cardholder data | A scope label that a policy enforces, and a matrix of allowed and refused flows (steps 33b to 33h) | [02.06](../02-networking/06-network-policies.md), [05.07](../05-security/07-admission-control-and-policy-as-code.md) |
| A green control is read as proof of a legal duty | Write the map's limits beside it | [05.09](../05-security/09-running-security-on-a-platform-team.md), the control map |

Drift is the simplest case. kube-bench passes a node file on one run and fails
it on the next, because someone changed the file's mode. The gate has to see
the change, and the failure has to stop the build. An earlier green run says
nothing about the file as it is now.

Accepted failures need an end date. An exception granted for one upgrade
stays in place for years unless something checks its date. The gate checks
the date each time it runs, and a lapsed exception fails it again.

A scanner can look green because it never checked. Kubescape skips the node
file checks when it reads only the API. Prowler marks many requirements
MANUAL. The Trivy Operator can show zero failures for a control that no one
ran. Treat each of those as a gap in the record, not as a pass.

Evidence has to stay the same after it leaves the pipeline. A checksum file
per bundle shows whether any file changed. A digest on the bundle, plus a
signature and an attestation, shows which bundle was signed and with which
key.

Retention cuts both ways. Keep evidence for the period the duty requires, and
no longer than that. The lab stamps each bundle with a retain-until date and
runs a sweep that lists the bundles past it. The period is a choice for the
compliance owner, not a number this guide can supply.

The compliance tool is also a privileged workload. The Trivy Operator's
ServiceAccount can read secrets in every namespace, so its rights are part of
your posture. Check them the way you check any other ServiceAccount, using
`kubectl auth can-i` against the API server.

A boundary can drift while the scans stay as they were. A benchmark control
such as CIS 5.3.2 asks only that every namespace has a NetworkPolicy, and an
allow-all policy satisfies it. Part 3a tests the boundary itself, with a
matrix of flows that the design allows or refuses, and runs it again after a
debug change that opens it.

The last row has no lab step, because no scan can show it. A control that
passes says that a check passed. It does not say that a legal duty is met.
SOC 2 is an attestation that an auditor gives against the AICPA's trust
services criteria. SSDF is a set of practices from NIST. Which duties apply to
you is a question for your counsel and your auditor, and a scanner cannot
answer it. Part 4 of the hands-on adds the two columns and says what the map
does not prove.

## Diagram

The flow below runs from the scanners to the auditor. The producers write
into one bundle, the bundle is pushed by digest and signed, and the index is
attested. A sweep lists what has passed its retain-until date. The auditor
pulls by digest and verifies every step again.

```mermaid
flowchart LR
  kb["kube-bench gate"] --> bun
  ks["Kubescape scan"] --> bun
  op["Trivy Operator reports"] --> bun
  pw["Prowler results"] --> bun
  kyv["Kyverno PolicyReports"] --> bun
  bun["Bundle, index, checksums"] --> push["Push by digest"]
  push --> sig["Sign the digest"]
  sig --> att["Attest the index"]
  att --> ret["Retain-until sweep"]
  ret --> aud["Auditor pulls and verifies"]
```

The control map sits between the bundle and the auditor. Each row joins a
CIS check, a SOC 2 criterion and an SSDF practice to the tool that produced
the evidence, its status and the file that holds it. A dash is an empty cell,
and a row with no evidence says so. These four rows are copied from step 35
of the lab:

```text
CIS     topic                         SOC 2  SSDF  source       status
4.1.1   kubelet service file perms    CC6.1  -     kube-bench   FAIL
5.2.2   privileged containers         CC6.1  PW.9  kyverno      pass
-       images pinned by digest       CC8.1  PS.2  kyverno      pass
-       change approved before merge  CC8.1  PW.7  manual       no evidence collected
```

[05.09](../05-security/09-running-security-on-a-platform-team.md) maps controls
to CIS, to the NSA and CISA guidance, and to NIST SP 800-190. This chapter adds
SOC 2 and SSDF, and the recurring bundle around the map.

The operator's compliance scanner is off in
[05.08](../05-security/08-audit-detection-and-incident-response.md), where
`operator.clusterComplianceEnabled` is `false`. This chapter switches it on
and does not repeat the install. For the cloud-side baseline and the 90-day
runbook, see [14.17][x1] and
[15.12](../15-day-to-day-production-ops/12-capstone-first-90-days.md).

## Hands-on: posture as code on a kind cluster

**Run it with its script.** The blocks below show what
[labs/18-11.sh](../examples/security-lab/labs/18-11.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-11.sh`.
It needs Linux on amd64 and a `kind-` context on a cluster you own. Steps 33a
to 33j come from
[labs/18-11-scope.sh](../examples/security-lab/labs/18-11-scope.sh).

This section runs a posture check on a kind cluster and wires it into a CI
gate. The gate checks a node against a CIS Benchmark, fails on any new
failing check, and fails again when an accepted failure's date has passed.
Later parts read the same cluster with four other scanners, keep Kyverno's
policy reports, and pack everything into a signed bundle. Part 3a adds the
scoping steps 33a to 33j, which a second script runs. Each step quotes the
transcript of one lab run.

### Lab header

- **Tier A, run on a GitHub Actions runner.** The runner is Ubuntu 26.04.1 LTS
  with 4 vCPU and about 16 GiB of memory. The lab script creates nothing on a
  cloud account. The cluster is one kind node, Kubernetes v1.37.0 on kind
  v0.33.0, with containerd 2.3.4. The client tools are kubectl v1.37.2 and
  Helm v3.22.1.
- **Tools.** kube-bench 0.16.0, Kubescape 4.0.21, Trivy 0.76.1, cosign 3.1.4
  and ORAS 1.4.0, which step 0 checks against their published SHA-256
  values. The Trivy Operator chart 0.38.1 and the Kyverno chart 3.9.2, which
  the lab checks against the digest their repository index publishes. The
  Prowler 5.54.0 image, pinned by manifest-list digest.
- **How to run it.** Use the Part 18 default, the `lab-on-runner` workflow,
  which builds a kind cluster on an Actions runner and runs the script there:
  `gh workflow run lab-on-runner.yml -f script=18-11 -f chapter=18-devsecops-practice/11-posture-and-compliance-as-code.md -f cluster=kind`.
  To run the script yourself, you need a linux/amd64 host. The script
  downloads `linux_amd64` and `Linux-64bit` release files and calls
  `sha256sum`. It also needs Docker on the same host as the kind node,
  because it runs `docker exec` and `docker cp` against the node and starts
  Prowler with `--network host`. A macOS host, or Docker Desktop on any host,
  is not supported. The twenty minutes of hands-on time assume the runner.
- **A clean cluster.** The cluster must not already run Kyverno or the Trivy
  Operator, for example from
  [05.07](../05-security/07-admission-control-and-policy-as-code.md) or
  [05.08](../05-security/08-audit-detection-and-incident-response.md). The
  script's preflight looks for their custom resource definitions, webhook
  configurations and cluster roles, and exits 2 before it creates anything if
  it finds one. The cleanup removes the custom resource definitions of both
  charts, and with them every policy and report of that kind, so it must never
  run over an install you want to keep.
- **Script and transcript.**
  [`labs/18-11.sh`](../examples/security-lab/labs/18-11.sh) runs every step
  below except the scoping steps of Part 3a, and
  [`evidence/18-11.txt`](../examples/security-lab/evidence/18-11.txt) is its
  recorded output. The recording is run 5 of 5 of the lab workflow, and the
  script's own timer read 208 s at the end: [Actions run 48683175123][x2]. The
  script refuses to run unless the kubectl context starts with `kind-`.
- **Scoping steps, a second script.**
  [`labs/18-11-scope.sh`](../examples/security-lab/labs/18-11-scope.sh) runs
  steps 33a to 33j, which Part 3a quotes. Its output is appended to the same
  transcript, after the first recording's cleanup. The recording is [Actions
  run 51048895471][scope-run], attempt 1, and the script's own timer read 204 s
  at the end. It is a separate script because it needs neither the Trivy
  Operator nor Prowler, and it downloads no binary. It installs only the
  Kyverno chart, checked against its published digest as in step 27, and it
  uses one BusyBox image pinned by digest. Run it with the same workflow,
  from a clone of the repository:

  ```bash
  gh workflow run lab-on-runner.yml \
    -f script=18-11-scope \
    -f chapter=18-devsecops-practice/11-posture-and-compliance-as-code.md \
    -f cluster=kind
  ```

  It refuses a kubectl context that does not start with `kind-`, and a cluster
  that already runs Kyverno, as the 18.11 script does. Both scripts use the
  namespace `p18-11-kyverno`, so run them one after the other, not together.
  The runner's cluster had etcd fsync on and no registry cache. At the end,
  step 33j read 1.07 GiB of memory in the node container, a memory pressure
  reading of 0.00, and 8 Pods in the lab namespaces, two of them Kyverno's.
  The script defines the functions `probe` and `matrix` and the variables
  `work` and `NODE`, which a block pasted on its own shell does not have.
- **Cleanup.** The 18.11 script creates four namespaces, all labelled
  `restricted`: `p18-11-app`, `p18-11-kyverno`, `p18-11-trivy` and
  `p18-11-prowler`. It also creates the Kyverno and Trivy Operator custom
  resource definitions and RBAC, four ClusterPolicies, one ClusterRole and its
  binding, a registry container named `p18-11-registry`, and files under
  `/opt/kb` on the kind node. It deletes all of it and waits for the
  namespaces to go. The transcript ends with 0 custom resource definitions, 0
  namespaces and 0 containers left. The scoping script creates four
  namespaces, all `restricted`: `p18-11-kyverno` and the three scope
  namespaces `p18-11-cde`, `p18-11-conn` and `p18-11-out`, which also carry
  the scope label. It also creates Kyverno's custom resource definitions and
  RBAC, one ClusterPolicy, and one label and one taint on the kind node. It
  deletes each of them and waits, and its transcript ends with 0 custom
  resource definitions, 0 `p18-11` namespaces, 0 node taints and 0 node labels
  left. Each script pulls its charts with
  `helm pull CHART --repo URL --version V`, so neither adds anything to your
  Helm repository list.
- **Lab variables.** The script sets the shell variables the blocks below
  use: `work` (a scratch directory made with `mktemp -d`), `ctx` (the kubectl
  context), `NODE` (the kind node's container), `KB_NODE_DIR` (`/opt/kb`),
  `MANIFEST` (the API server's pod specification file), `ORIG_MODE`, `REG`
  (`localhost:5000`), `PROWLER_IMAGE` and, later, `D` (the bundle digest) and
  `PW_CSV`. A block pasted on its own shell has none of them. Run the script,
  or set them first.
- **A deliberate change to a node.** Step 7 makes a file on the kind node
  world-writable, and step 8 restores it. Do not run it against a cluster you
  care about.
- **What did not work the first time.** Four things failed in runs 1 to 3, and
  the script now handles each one.
  - kube-bench was copied to `/tmp` on the kind node, which is a tmpfs, so the
    file `docker cp` wrote was hidden from the node's view. The lab copies it
    to `/opt/kb`.
  - The Prowler container exited 126 when the run forced it to the runner's
    UID. The cause was not investigated, and the lab runs the image as its own
    user.
  - The first version of the `run` helper printed every command before any
    output, so the transcript could not be read in order. It now prints each
    command and then its output.
  - Namespaces stayed `Terminating` until the cleanup waited for them.

### Step 0: the tools, checked before anything runs

The lab downloads each release binary with `fetch`, a function the script
defines. It downloads the file and the checksum list the release publishes,
then checks the file twice: against that list, and against the SHA-256 pinned
in the script. Each download therefore prints two `OK` lines. If either check
fails, the helper deletes the file and the lab stops before it unpacks
anything.

```bash
fetch() {
  local f=${1##*/}
  rm -f "$f"
  if curl -fsSL -o "$f" "$1" && curl -fsSL -o "$f.sums" "$2" &&
    grep " $f\$" "$f.sums" | sha256sum -c - &&
    echo "$3  $f" | sha256sum -c -; then
    return 0
  fi
  # Fail closed: a download that did not pass both checks must not stay behind
  # for the tar and install lines after the run block to pick up.
  rm -f "$f"
  echo "fetch: $f did not pass its checksum checks; removed" >&2
  return 1
}
```

The call takes the file URL, the checksum list URL and the pinned hash.

```bash
fetch https://github.com/aquasecurity/kube-bench/releases/download/v0.16.0/kube-bench_0.16.0_linux_amd64.tar.gz https://github.com/aquasecurity/kube-bench/releases/download/v0.16.0/kube-bench_0.16.0_checksums.txt 82dbc7e598740dc9344d41f8ad0b8210d57c4c00bdb2c5f1d8a69a2b98baddcf
```

<!-- gate: output -->
```
kube-bench_0.16.0_linux_amd64.tar.gz: OK
kube-bench_0.16.0_linux_amd64.tar.gz: OK
```

```bash
fetch https://github.com/kubescape/kubescape/releases/download/v4.0.21/kubescape_4.0.21_linux_amd64 https://github.com/kubescape/kubescape/releases/download/v4.0.21/checksums.sha256 7a997a0d46ea37f83fa33d318e615721f569f3721b36a96f7f2c0254b6570fae
```

<!-- gate: output -->
```
kubescape_4.0.21_linux_amd64: OK
kubescape_4.0.21_linux_amd64: OK
```

```bash
fetch https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_Linux-64bit.tar.gz https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_checksums.txt c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0
```

<!-- gate: output -->
```
trivy_0.76.1_Linux-64bit.tar.gz: OK
trivy_0.76.1_Linux-64bit.tar.gz: OK
```

```bash
fetch https://github.com/sigstore/cosign/releases/download/v3.1.4/cosign-linux-amd64 https://github.com/sigstore/cosign/releases/download/v3.1.4/cosign_checksums.txt 424e2c97d0b45fd7a6b608a87f090f35633f4c23ece5f092d48bba11aaf4bbfa
```

<!-- gate: output -->
```
cosign-linux-amd64: OK
cosign-linux-amd64: OK
```

```bash
fetch https://github.com/oras-project/oras/releases/download/v1.4.0/oras_1.4.0_linux_amd64.tar.gz https://github.com/oras-project/oras/releases/download/v1.4.0/oras_1.4.0_checksums.txt d8e1dce2fd8ce996f1d901845b688eb0cf505a6082897606f053825bb47935d1
```

<!-- gate: output -->
```
oras_1.4.0_linux_amd64.tar.gz: OK
oras_1.4.0_linux_amd64.tar.gz: OK
```

Next, the lab checks that each tool reports the version it was pinned to.

```bash
trivy --version | head -1
```

<!-- gate: output -->
```
Version: 0.76.1
```

```bash
kubescape version | head -1
```

<!-- gate: output -->
```
Your current version is: v4.0.21
```

```bash
cosign version | grep GitVersion
```

<!-- gate: output -->
```
GitVersion:    v3.1.4
```

```bash
oras version | head -1
```

<!-- gate: output -->
```
Version:        1.4.0
```

```bash
"$work/kb-node/kube-bench" version
```

<!-- gate: output -->
```
0.16.0
```

```bash
helm version --short
```

<!-- gate: output -->
```
v3.22.1+gd6c1a0e
```

```bash
kubectl version --client -o json | jq -r '.clientVersion.gitVersion'
```

<!-- gate: output -->
```
v1.37.2
```

```bash
kubectl get node -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}{"\n"}'
```

<!-- gate: output -->
```
v1.37.0
```

### Part 1: kube-bench as a CI gate

kube-bench checks a Kubernetes node against a CIS Benchmark. Run directly on a
node, it needs root and reads the node's own configuration files. The
project's docs describe the options for running it [on a node, in a container
and as a Job][x3].

The lab pins kube-bench v0.16.0 and the `cis-1.12` benchmark. The v0.17.0
release was published on 2026-11-30 and adds CIS-2.0 support. The lab stays on
v0.16.0 because [05.06][x4] pins it, and the failing checks it records are the
ones this part compares against. The CIS site lists the Kubernetes benchmark
as version 2.1.0 on 2026-12-11 and does not list 1.12, whose archived versions
sit in CIS Workbench ([CIS Kubernetes Benchmark][x5]). The `cis-1.12`
numbering is therefore a pinned choice, not the newest.

#### Run it on the node

Step 1 copies the kube-bench release into the kind node. The first command
checks what the node has, and the rest copy the binary and its profiles to
`/opt/kb`.

```bash
docker exec "$NODE" sh -c 'command -v ps && uname -sr'
```

<!-- gate: output -->
```
/usr/bin/ps
Linux 7.0.0-1020-azure
```

```bash
docker exec "$NODE" rm -rf "$KB_NODE_DIR"
docker cp kb-node "$NODE:$KB_NODE_DIR" && echo "copied to $KB_NODE_DIR on the node"
```

<!-- gate: output -->
```
copied to /opt/kb on the node
```

```bash
docker exec "$NODE" "$KB_NODE_DIR/kube-bench" version
```

<!-- gate: output -->
```
0.16.0
```

```bash
ls kb-node/cfg | grep -c . | xargs echo "profile directories shipped in the release:"
```

<!-- gate: output -->
```
profile directories shipped in the release: 49
```

```bash
ls kb-node/cfg | grep 'cis-1.12'
```

<!-- gate: output -->
```
cis-1.12
```

Step 2 is one run with the benchmark pinned to `cis-1.12`. The `kb_run`
helper runs kube-bench on the node through `docker exec` and writes the JSON
result to the file you name. The lab sets `--exit-code 10`, so the run exits
10 when a check fails. A WARN does not change the exit code: that was tested
on the release binary, as the section under the hood says. The helper is
below, so you can see the flags.

```bash
kb_run() {
  docker exec "$NODE" "$KB_NODE_DIR/kube-bench" run --config-dir "$KB_NODE_DIR/cfg" \
    --benchmark cis-1.12 --json --outputfile "$KB_NODE_DIR/results.json" --exit-code 10 >/dev/null 2>kb.err
  local rc=$?
  docker cp "$NODE:$KB_NODE_DIR/results.json" "$1" >/dev/null
  echo "kube-bench exit=$rc"
  jq -c '.Totals' "$1"
}
```

```bash
kb_run kb-results.json
```

<!-- gate: output -->
```
kube-bench exit=10
{"total_pass":68,"total_fail":12,"total_warn":51,"total_info":0}
```

```bash
jq -r '.Controls[]|"section \(.id) \(.text): pass \(.total_pass) fail \(.total_fail) warn \(.total_warn)"' kb-results.json
```

<!-- gate: output -->
```
section 1 Control Plane Security Configuration: pass 39 fail 10 warn 11
section 2 Etcd Node Configuration: pass 7 fail 0 warn 0
section 3 Control Plane Configuration: pass 0 fail 0 warn 5
section 4 Worker Node Security Configuration: pass 17 fail 2 warn 6
section 5 Kubernetes Policies: pass 5 fail 0 warn 29
```

Step 3 lists the failing checks by ID. These are the twelve FAILs that the
gate compares against later.

```bash
jq -r '.Controls[].tests[].results[]|select(.status=="FAIL")|"\(.test_number) \(.test_desc)"' kb-results.json
```

<!-- gate: output -->
```
1.1.12 Ensure that the etcd data directory ownership is set to etcd:etcd (Automated)
1.2.5 Ensure that the --kubelet-certificate-authority argument is set as appropriate (Automated)
1.2.15 Ensure that the --profiling argument is set to false (Automated)
1.2.16 Ensure that the --audit-log-path argument is set (Automated)
1.2.17 Ensure that the --audit-log-maxage argument is set to 30 or as appropriate (Automated)
1.2.18 Ensure that the --audit-log-maxbackup argument is set to 10 or as appropriate (Automated)
1.2.19 Ensure that the --audit-log-maxsize argument is set to 100 or as appropriate (Automated)
1.2.30 Ensure that the --service-account-extend-token-expiration parameter is set to false (Automated)
1.3.2 Ensure that the --profiling argument is set to false (Automated)
1.4.1 Ensure that the --profiling argument is set to false (Automated)
4.1.1 Ensure that the kubelet service file permissions are set to 600 or more restrictive (Automated)
4.1.9 If the kubelet config.yaml configuration file is being used validate permissions set to 600 or more restrictive (Automated)
```

Those are the same twelve FAIL checks that [05.06][x4] records for kube-bench
v0.16.0 on the lab's kind control-plane node.

Step 4 looks at section 5, the Kubernetes policies section. It is the part
of the benchmark that kube-bench cannot check from the node. The first command
counts its statuses, the second reads check 5.2.2, and the third lists the
five that PASS.

```bash
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|.status' kb-results.json | sort | uniq -c
```

<!-- gate: output -->
```
      5 PASS
     29 WARN
```

```bash
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|select(.test_number=="5.2.2")|"\(.test_number) \(.status) \(.test_desc)"' kb-results.json
```

<!-- gate: output -->
```
5.2.2 WARN Minimize the admission of privileged containers (Manual)
```

```bash
jq -r '.Controls[]|select(.id=="5")|.tests[].results[]|select(.status=="PASS")|"\(.test_number) \(.status) \(.test_desc)"' kb-results.json
```

<!-- gate: output -->
```
5.1.2 PASS Minimize access to secrets (Manual)
5.1.4 PASS Minimize access to create pods (Manual)
5.2.3 PASS Minimize the admission of containers wishing to share the host process ID namespace (Manual)
5.2.4 PASS Minimize the admission of containers wishing to share the host IPC namespace (Manual)
5.2.6 PASS Minimize the admission of containers with allowPrivilegeEscalation (Manual)
```

Section 5 holds 34 checks in this run, 5 PASS and 29 WARN, and none of the 34
is an automated check: the policy checks need a person or another tool. The
five PASS lines are marked `(Manual)` as well. The transcript does not say why
kube-bench reports a manual check as PASS, and this chapter did not look into
it, so do not rely on those five without a look of your own. [05.10][x6]
recorded 63 pass, 12 fail and 56 warn for its own run of the same benchmark,
and its section 5 was 0 PASS and 34 WARN. That run was an in-cluster Job, and
this one is the binary on the node. The failures match, and the whole
difference of five is section 5: the five `(Manual)` checks above are PASS
here and WARN there. That is a reason to store each run with its run mode and
compare runs, not to quote one. The later parts of this chapter read section 5
with scanners that read policy from the API.

#### The gate

A failing run is not a failed build by itself. The gate decides which failures
matter. It reads the results file and a list of accepted failures. Each
accepted entry has a check ID, an expiry date and a reason, and lines that
start with `#` are comments. The gate applies three rules:

- A failing check with no accepted entry is NEW, and the gate fails.
- An accepted entry whose date has passed is EXPIRED, and the gate fails.
- An accepted entry for a check that no longer fails is stale. The gate
  reports it and does not fail.

The gate has one more rule, and it matters most: it fails closed. A results
file that is not JSON, is empty, is missing, or lists no checks makes the
gate print `gate: results unreadable or empty` and exit 2. Without that rule,
a crashed kube-bench or a failed `docker cp` leaves nothing to compare, and
the gate reports no failures and passes, which is a scanner that shows green
because it never looked. An unreadable accepted list exits 2 as well.

The whole gate is a short shell script, and the lab writes it to `kb-gate.sh`.
The comparison `[[ "$exp" < "$today" ]]` works on dates because an ISO date
sorts as text in date order.

```bash
#!/usr/bin/env bash
# usage: kb-gate.sh RESULTS.json ACCEPTED.txt
# ACCEPTED.txt holds one line per accepted failure: ID EXPIRES-YYYY-MM-DD REASON
res=$1 acc=$2 today=$(date -u +%F) rc=0
# Fail closed: an unreadable or empty result is not a clean one.
jq -e '[.Controls[].tests[].results[]]|length>0' "$res" >/dev/null 2>&1 || { echo "gate: results unreadable or empty"; exit 2; }
[ -r "$acc" ] || { echo "gate: accepted list unreadable"; exit 2; }
jq -r '[.Controls[].tests[].results[]|select(.status=="FAIL")|.test_number]|unique[]' "$res" | sort > gate-failing.txt
grep -v '^#' "$acc" | awk 'NF {print $1, $2}' | sort > gate-accepted.txt
while read -r id exp; do
  grep -qx "$id" gate-failing.txt || { echo "stale:   $id is accepted and no longer fails"; continue; }
  [[ "$exp" < "$today" ]] && { echo "EXPIRED: $id was accepted until $exp"; rc=1; }
done < gate-accepted.txt
while read -r id; do
  awk -v i="$id" '$1 == i {f = 1} END {exit !f}' gate-accepted.txt || { echo "NEW:     $id fails and nobody accepted it"; rc=1; }
done < gate-failing.txt
echo "gate: $(wc -l < gate-failing.txt | tr -d ' ') failing, $(wc -l < gate-accepted.txt | tr -d ' ') accepted, exit $rc"
exit $rc
```

The accepted list has one line per failure. The lab writes twelve, one for
each failing check from step 3, each dated 180 days ahead, with a reason.
These three show the shape, with the date left as a placeholder:

```text
# ID  EXPIRES  REASON. Each line is a failure someone accepted, with a date.
1.1.12 <expiry> kind runs etcd as root, so its data directory is not etcd:etcd. Lab cluster only.
1.2.15 <expiry> kubeadm leaves --profiling at its default. Lab cluster only.
4.1.1 <expiry> kind writes the kubelet service file with mode 644. Lab cluster only.
```

Step 5 counts the accepted entries and runs the gate on the first result.

```bash
grep -vc '^#' accepted.txt | xargs echo "accepted entries:"
```

<!-- gate: output -->
```
accepted entries: 12
```

```bash
./kb-gate.sh kb-results.json accepted.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
gate: 12 failing, 12 accepted, exit 0
gate exit=0
```

Twelve checks fail and all twelve are accepted, so the gate passes. The
accepted list is what lets a known failure pass without hiding it. Every
failure still prints in the result.

#### Stored results

Step 6 stores the result under a name that carries the UTC time and the
benchmark, and writes a checksum next to it. A series of dated files is what
lets you answer "show me March" later.

```bash
stamp=$(date -u +%Y%m%dT%H%M%SZ)
```

```bash
cp kb-results.json "results/$stamp-kube-bench-cis-1.12.json"
```

```bash
(cd results && sha256sum ./*.json | tee SHA256SUMS | sed 's/^[0-9a-f]\{64\}/<sha256>/')
```

<!-- gate: output -->
```
<sha256>  ./20261211T003908Z-kube-bench-cis-1.12.json
```

The `sed` replaces the hash in what the command prints, so the output shows
`<sha256>` where the checksum sits. The checksum itself is in `SHA256SUMS`.
The next command checks the file against it.

```bash
(cd results && sha256sum -c SHA256SUMS)
```

<!-- gate: output -->
```
./20261211T003908Z-kube-bench-cis-1.12.json: OK
```

#### Drift, caught

Steps 7 and 8 are deliberate. Step 7 makes the API server's pod specification
file world-writable on the node, so the gate has real drift to catch. The
first line shows the mode before the change, which the lab read with
`stat -c %a` just before. `$MANIFEST` is the file
`/etc/kubernetes/manifests/kube-apiserver.yaml` on the node.

```bash
echo "mode before: $ORIG_MODE"
```

<!-- gate: output -->
```
mode before: 600
```

```bash
docker exec "$NODE" chmod 777 "$MANIFEST"
```

The chmod command prints nothing. The next two commands run kube-bench again
and the gate on the new result.

```bash
kb_run kb-drift.json
```

<!-- gate: output -->
```
kube-bench exit=10
{"total_pass":67,"total_fail":13,"total_warn":51,"total_info":0}
```

```bash
./kb-gate.sh kb-drift.json accepted.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
NEW:     1.1.1 fails and nobody accepted it
gate: 13 failing, 12 accepted, exit 1
gate exit=1
```

The gate reports one new failure, 1.1.1, which checks the permissions of the
API server's pod specification file, and it exits 1. The kube-bench exit code
was 10 on both runs, because it counts failures. Only the gate told the two
runs apart, which is why the gate reads the results file and not the exit code
alone.

Step 8 restores the mode, runs kube-bench again, and runs the gate.

```bash
docker exec "$NODE" chmod "$ORIG_MODE" "$MANIFEST" && echo "mode restored: $(docker exec "$NODE" stat -c %a "$MANIFEST")"
```

<!-- gate: output -->
```
mode restored: 600
```

```bash
ORIG_MODE=''
```

```bash
kb_run kb-after.json
```

<!-- gate: output -->
```
kube-bench exit=10
{"total_pass":68,"total_fail":12,"total_warn":51,"total_info":0}
```

```bash
./kb-gate.sh kb-after.json accepted.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
gate: 12 failing, 12 accepted, exit 0
gate exit=0
```

Once the mode is back to 600, the run returns to 68 pass and 12 fail, and the
gate is clean again.

#### An accepted failure that lapsed

Step 9 is deliberate as well. It has two parts, and this is the first. It runs
the gate on the first result with a second accepted list, `accepted-lapsed.txt`. The lab makes that list from the
first by changing the date on the 1.2.15 line to 30 days ago.

```bash
./kb-gate.sh kb-results.json accepted-lapsed.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
EXPIRED: 1.2.15 was accepted until 2026-11-11
gate: 12 failing, 12 accepted, exit 1
gate exit=1
```

The check still fails, and its acceptance no longer counts once the date has
passed. The gate therefore exits 1, even though the failure was accepted at
the time. The run is dated 2026-12-11 UTC, which is after 2026-11-11. When an
accepted failure expires, you have two choices: fix the check, or write a new
entry with a fresh reason and a new date. Either one leaves a record that a
reviewer can read.

#### A gate that cannot read its input

The second part of step 9 feeds the gate a results file that is empty, and
then one that does not exist. These stand for a kube-bench run that crashed
and a `docker cp` that failed. The gate must not pass either of them.

```bash
printf '' > kb-empty.json
```

```bash
./kb-gate.sh kb-empty.json accepted.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
gate: results unreadable or empty
gate exit=2
```

```bash
./kb-gate.sh kb-missing.json accepted.txt; echo "gate exit=$?"
```

<!-- gate: output -->
```
gate: results unreadable or empty
gate exit=2
```

Exit 2 is a third outcome next to pass and fail: the gate did not look. Treat
it as a failed job. A file with the right shape but no checks in it, such as
`{"Controls":[]}`, gets the same answer, because the gate requires at least
one result. Without the check, jq's error goes to stderr, the failing list is
empty, every accepted entry is reported as stale and the gate exits 0.

The gate only reads a file. The job around it should also fail on
kube-bench's own exit code. With `--exit-code 10`, kube-bench exits 10 when a
check fails, as steps 2 and 7 show, and 0 when none does. Treat any other
code as kube-bench not having finished, and fail the job on it. The lab's `kb_run` prints the exit
code but does not act on it, because the transcript has to continue past the
deliberate failures.

#### A schedule

The lab runs the gate once, on demand. A schedule is what turns it into a
habit, and the lab did not run one. This is cited from GitHub's documentation
and not shown by the transcript. A scheduled GitHub Actions workflow runs a
job on a cron expression. Four facts shape it:

- Scheduled workflows use five-field cron syntax in UTC. The shortest interval
  is once every 5 minutes, and a run can be delayed during periods of high
  load ([events that trigger workflows][x7]).
- Scheduled workflows run only on the default branch.
- In a public repository, scheduled workflows are disabled automatically when
  no repository activity has occurred for 60 days. Re-enable the workflow, or
  keep the repository active, to keep the gate running.
- By default, GitHub keeps build logs and artifacts for 90 days ([download
  workflow artifacts][x8]). Keep the results somewhere with a longer retention
  if an auditor will ask for them later.

Running the scan as a Job inside the cluster is another option, and the lab
did not use it either. As the kube-bench docs explain, a container needs the
host PID namespace and host mounts, and a Job needs host PID. That puts the
namespace below `restricted`, so a manifest for such a Job is insecure on
purpose. It belongs on a lab cluster only, with its own marker, and this
chapter does not include one.

### Part 2: scanners that read the API, beside kube-bench

Part 1 ran kube-bench on the node, where the benchmark's file checks can
be read. The scanners in this part read the API instead. They list the
objects the cluster holds, such as Pods, Namespaces and DaemonSets, and
judge each one against a control. They run from outside the cluster through
a kubeconfig context, so they need no shell on a node. The trade-off is
the same as the reach. A control that needs a file on the node cannot be
judged from the API, and the scanner reports it as skipped.

Kubescape and Trivy overlap but do not agree on their numbers, so read both
reports. The Trivy Operator and Prowler follow them, and a comparison with
kube-bench closes the part. Kubescape 4.0.21 and Trivy 0.76.1 are the
releases this lab ran. Their release pages are
[Kubescape 4.0.21](https://github.com/kubescape/kubescape/releases/tag/v4.0.21)
and [Trivy 0.76.1](https://github.com/aquasecurity/trivy/releases/tag/v0.76.1).
Check the version you run before you compare your numbers with these.

The commands below come from the lab transcript, in
[the evidence file](../examples/security-lab/evidence/18-11.txt). `$ctx`
holds the kubeconfig context of the lab cluster.

#### Kubescape

Kubescape reads its frameworks from data files. Step 10 fetches them once
into a local directory, so the scan reads them from disk. The scan then
needs no download at run time, which is what the offline form depends on.

```bash
kubescape download artifacts --output art 2>&1 | tail -2
```

<!-- gate: output -->
```text
{"level":"info","ts":"2026-12-11T00:39:33Z","msg":"Downloaded","artifact":"framework","name":"ClusterScan","path":"art/clusterscan.json"}
{"level":"info","ts":"2026-12-11T00:39:33Z","msg":"Downloaded","attack tracks":"attack-tracks","path":"art/attack-tracks.json"}
```

```bash
ls art | wc -l | xargs echo "files in art/:"
```

<!-- gate: output -->
```text
files in art/: 20
```

```bash
kubescape list frameworks 2>/dev/null | grep -E 'SOC2|NSA|cis-v1.12.0|MITRE'
```

<!-- gate: output -->
```text
│         MITRE         │
│          NSA          │
│          SOC2         │
│      cis-v1.12.0      │
```

The download wrote 20 files. The grep above filters the framework list
down to the four names it matches: MITRE, NSA, SOC2 and cis-v1.12.0. The
release lists more frameworks than that.

Step 11 scans the cluster against the NSA and CIS 1.12 frameworks in one
run. The compliance threshold is set to 95 on purpose, so that the run
fails and the gate can be seen to fire. The help text of the v4.0.21 binary
(`kubescape scan --help`, which the lab transcript does not capture) describes
`--compliance-threshold` as "the percent below which the command fails and
returns exit code 1". The
[Kubescape scanning docs](https://kubescape.io/docs/scanning/) word it as
"exit code 1 if the compliance score is below the given percent".

```bash
kubescape scan framework nsa,cis-v1.12.0 --use-artifacts-from art --keep-local --kube-context "$ctx" --format json --format-version v2 --output ks-cis.json --compliance-threshold 95 >ks.out 2>ks.err; echo "kubescape exit=$?"
```

<!-- gate: output -->
```text
kubescape exit=1
```

```bash
grep -E 'compliance-score|below permitted' ks.out ks.err | head -3
```

<!-- gate: output -->
```text
ks.err:Overall compliance-score (100- Excellent, 0- All failed): 37
ks.err:Error: scan compliance-score is below permitted threshold: 36.61 (compliance-threshold: 95.00)
```

The overall figure printed is 37. The gate compares 36.61, which is below
95, so the exit code is 1. Each framework has its own score, and the
per-framework numbers come next.

```bash
jq -r '.summaryDetails.frameworks[]|"\(.name): compliance score \(.complianceScore), controls \(.controls|length)"' ks-cis.json
```

<!-- gate: output -->
```text
NSA: compliance score 46.685574, controls 26
cis-v1.12.0: compliance score 34.523235, controls 131
```

```bash
jq -r '[.summaryDetails.controls[].status]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' ks-cis.json
```

<!-- gate: output -->
```text
failed=63 passed=38 skipped=55
```

Do not read the 37 as a pass rate. The transcript shows one overall
number and does not show how it is built, and the scanning docs do not
give the formula in the sources this chapter was checked against. The
three status counts sit beside it: 38 passed, 63 failed and 55 skipped.
Those add to 156, one fewer than the 157 controls in the two frameworks
(26 and 131). The status list is keyed by control ID, so a control that
sits in both frameworks would be counted once. The transcript does not
show whether that is the cause. A skipped control is not a passed one. It
is a control the scan did not judge, and the 55 are a third of the 156.

Step 12 shows which controls the scan could not evaluate from the API
alone.

```bash
jq -r '.summaryDetails.controls|to_entries[]|select(.value.status!="passed" and .value.status!="failed")|"\(.value.status)\t\(.key)\t\(.value.name)"' ks-cis.json | sort | head -8
```

<!-- gate: output -->
```text
skipped C-0069  Disable anonymous access to Kubelet service
skipped C-0070  Enforce Kubelet client TLS authentication
skipped C-0092  CIS-1.1.1 Ensure that the API server pod specification file permissions are set to 600 or more restrictive
skipped C-0093  CIS-1.1.2 Ensure that the API server pod specification file ownership is set to root:root
skipped C-0094  CIS-1.1.3 Ensure that the controller manager pod specification file permissions are set to 600 or more restrictive
skipped C-0095  CIS-1.1.4 Ensure that the controller manager pod specification file ownership is set to root:root
skipped C-0096  CIS-1.1.5 Ensure that the scheduler pod specification file permissions are set to 600 or more restrictive
skipped C-0097  CIS-1.1.6 Ensure that the scheduler pod specification file ownership is set to root:root
```

```bash
jq -r '.summaryDetails.controls|to_entries[]|select(.value.status=="skipped")|.key' ks-cis.json | wc -l | xargs echo "skipped controls:"
```

<!-- gate: output -->
```text
skipped controls: 55
```

The head of the list is file permission and ownership checks on the
control plane's pod spec files, such as CIS 1.1.1 (C-0092). The list also
has kubelet checks, such as C-0069 and C-0070. None of these is a passed
control. The file checks read the node's disk and the kubelet checks read
its configuration, and an API-only scan cannot read either. The scanning
help text of v4.0.21 lists a `--host-scan` flag for the host side, and the
scanning docs point to the Kubescape Operator for host data. The lab ran
neither, so this section does not show what they report. Until a host scan or an
operator covers these controls, they stay skipped, and the score cannot
count them as met.

Step 13 shows that a control judges a kind of object. The object decides
the resource ID that a failure is reported against.

```bash
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0193" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-1) "/" $NF}' | sort | head -5
```

<!-- gate: output -->
```text
Namespace/default
Namespace/kube-node-lease
Namespace/kube-public
Namespace/kube-system
Namespace/local-path-storage
```

```bash
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0057" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-2) "/" $(NF-1) "/" $NF}' | sort
```

<!-- gate: output -->
```text
kube-system/DaemonSet/kube-proxy
```

CIS 5.2.2, "Minimize the admission of privileged containers", is control
C-0193 in the cis-v1.12.0 framework. It fails on Namespace objects, and the
command prints only the first five, sorted. The NSA control C-0057 fails on
one object, the `kube-proxy` DaemonSet in `kube-system`. A failure is
therefore a fact about one kind of object. Read which object a failure names
before you decide what to fix.

#### trivy k8s

`trivy k8s` reads the same kind of objects and checks them against a
compliance spec. Step 14 uses the Pod Security restricted profile, the
level that [05.02](../05-security/02-pod-security.md) teaches. The run
turns the node collector off and skips image scans. It reads only the
misconfiguration scanner over the objects.

By default, `trivy k8s` starts a node-collector job on each node, in a
namespace named `trivy-temp`, to read node files. The Trivy docs mark that
feature as experimental. `--disable-node-collector` leaves those node
findings out of the run, the same way the Kubescape run skipped its file
checks.

```bash
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-pss-restricted-0.1 --report summary --format table --exit-code 1 --quiet >trivy-pss.txt 2>trivy-k8s.err; echo "trivy exit=$?"
```

<!-- gate: output -->
```text
trivy exit=0
```

```bash
head -24 trivy-pss.txt
```

<!-- gate: output -->
```text

Summary Report for compliance: Kubernetes Pod Security Standards - Restricted
┌────┬──────────┬──────────────────────────┬────────┬────────┐
│ ID │ Severity │       Control Name       │ Status │ Issues │
├────┼──────────┼──────────────────────────┼────────┼────────┤
│ 1  │   HIGH   │ HostProcess              │  PASS  │   0    │
│ 2  │   HIGH   │ Host Namespaces          │  PASS  │   0    │
│ 3  │   HIGH   │ Privileged Containers    │  FAIL  │   1    │
│ 4  │  MEDIUM  │ Capabilities             │  FAIL  │   2    │
│ 5  │  MEDIUM  │ HostPath Volumes         │  FAIL  │   6    │
│ 6  │   HIGH   │ host ports               │  FAIL  │   4    │
│ 7  │   HIGH   │ AppArmor                 │  PASS  │   0    │
│ 8  │  MEDIUM  │ SELinux                  │  PASS  │   0    │
│ 9  │  MEDIUM  │ /proc Mount Type         │  PASS  │   0    │
│ 10 │  MEDIUM  │ Seccomp                  │  FAIL  │   4    │
│ 11 │  MEDIUM  │ Sysctls                  │  PASS  │   0    │
│ 12 │   LOW    │ Volume Types             │  PASS  │   0    │
│ 13 │  MEDIUM  │ Privilege Escalation     │  FAIL  │   7    │
│ 14 │  MEDIUM  │ Running as Non-root      │  FAIL  │   8    │
│ 15 │   LOW    │ Running as Non-root user │  PASS  │   0    │
│ 16 │   LOW    │ Seccomp                  │  FAIL  │   4    │
│ 17 │   LOW    │ Capabilities             │  FAIL  │   7    │
└────┴──────────┴──────────────────────────┴────────┴────────┘
```

The table has 17 controls, and 9 of them are FAIL. Their issue counts run
from 1 to 8, and each FAIL row is a rule from the restricted level.

Step 15 runs the same scan as JSON. The exit code from step 14 did not
show the failures, so a script reads the failing controls from the report.

```bash
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-pss-restricted-0.1 --report summary --format json --output trivy-pss.json --quiet 2>>trivy-k8s.err; echo "trivy exit=$?"
```

<!-- gate: output -->
```text
trivy exit=0
```

```bash
jq -c 'keys' trivy-pss.json
```

<!-- gate: output -->
```text
["ID","SummaryControls","Title"]
```

```bash
jq -r '.SummaryControls[]|select(.TotalFail>0)|"\(.ID) \(.Name) failing=\(.TotalFail)"' trivy-pss.json | head -12
```

<!-- gate: output -->
```text
3 Privileged Containers failing=1
4 Capabilities failing=2
5 HostPath Volumes failing=6
6 host ports failing=4
10 Seccomp failing=4
13 Privilege Escalation failing=7
14 Running as Non-root failing=8
16 Seccomp failing=4
17 Capabilities failing=7
```

The exit code is the finding here. Step 14 passed `--exit-code 1` and
Trivy returned 0, although 9 controls were FAIL in its own summary. The
lab therefore reads `.SummaryControls[]` from the JSON report and does not
trust the exit code. This is an observation of Trivy 0.76.1, and no
upstream page documents it. Test the exit code of your own Trivy version
against a scan with known failures before you rely on it in a gate.

Step 16 reads the NSA spec in detail. Its report is `k8s-nsa-1.0`, which
Trivy titles "National Security Agency - Kubernetes Hardening Guidance
v1.0". The run uses `--report all`, so each spec entry lists its results.

```bash
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig --compliance k8s-nsa-1.0 --report all --format json --output trivy-nsa.json --quiet 2>>trivy-k8s.err; echo "trivy exit=$?"
```

<!-- gate: output -->
```text
trivy exit=0
```

```bash
jq -c '{ID,Title}' trivy-nsa.json
```

<!-- gate: output -->
```text
{"ID":"k8s-nsa-1.0","Title":"National Security Agency - Kubernetes Hardening Guidance v1.0"}
```

```bash
jq -r '.Results[]|select(.ID=="1.2")|.Results[]?|"\(.Target) \([.Misconfigurations[]?.ID]|unique|join(","))"' trivy-nsa.json | head -5
```

<!-- gate: output -->
```text
DaemonSet/kube-proxy KSV-0017
```

```bash
jq -r '.Results[]|"\(.ID) \(.Name) severity=\(.Severity) results=\((.Results//[])|length)"' trivy-nsa.json | head -8
```

<!-- gate: output -->
```text
1.0 Non-root containers severity=MEDIUM results=8
1.1 Immutable container file systems severity=LOW results=7
1.2 Preventing privileged containers severity=HIGH results=1
1.3 Share containers process namespaces severity=HIGH results=0
1.4 Share host process namespaces severity=HIGH results=6
1.5 Use the host network severity=HIGH results=0
1.6 Run with root privileges or with root group membership severity=LOW results=0
1.7 Restricts escalation to root privileges severity=MEDIUM results=7
```

The spec is one control per line, and the lab prints the first eight. Entry
1.2, "Preventing privileged containers", has one result, and that result is
the `DaemonSet/kube-proxy` object. Kubescape's C-0057 also named a
`kube-proxy` DaemonSet in `kube-system`. The two tools number their
controls differently, so compare objects, not control IDs.

The Trivy Operator runs the same kind of read inside the cluster, on a
schedule. [05.08](../05-security/08-audit-detection-and-incident-response.md)
covers it. The one-shot scans above write their reports to local files only.

#### Trivy Operator ClusterComplianceReport

The Trivy Operator from [05.08][r1] can also write a `ClusterComplianceReport`
for each benchmark it knows. 05.08 installs it with
`operator.clusterComplianceEnabled` set to `false`. Here the compliance
scanner is on, and the operator runs in a namespace of its own,
`p18-11-trivy`, labelled `restricted`. The chart is the pair the guide pins:
chart `0.38.1` with app `0.36.1`. The namespace comes first.

```yaml
# trivy-ns.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-trivy
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

The values file sets the chart's security values: a non-root user, a read-only
root filesystem, no privilege escalation, every capability dropped and the
default seccomp profile, for the operator and for its scan jobs. It pins the
operator and Trivy images by digest. It turns off the scanners the lab does
not need, including `infraAssessmentScannerEnabled`, which is why no node
files are read, and it turns on `clusterComplianceEnabled`. The compliance
cron is set to every minute so that the reports appear during a lab run. The
chart's default is `0 */6 * * *`.

```yaml
# trivy-values.yaml
podSecurityContext:
  runAsNonRoot: true
  runAsUser: 10000
  runAsGroup: 10000
  seccompProfile:
    type: RuntimeDefault
securityContext:
  privileged: false
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
operator:
  scanJobsConcurrentLimit: 1
  vulnerabilityScannerEnabled: false
  sbomGenerationEnabled: false
  exposedSecretScannerEnabled: false
  configAuditScannerEnabled: true
  rbacAssessmentScannerEnabled: true
  infraAssessmentScannerEnabled: false
  clusterComplianceEnabled: true
trivyOperator:
  scanJobPodTemplatePodSecurityContext:
    runAsNonRoot: true
    runAsUser: 10000
    runAsGroup: 10000
    seccompProfile:
      type: RuntimeDefault
image:
  tag: "0.36.1@sha256:05191a514247ae644dd5cc71306a94f44faff0a6a3fa817235911b911ecebcb9"
trivy:
  image:
    tag: "0.76.1@sha256:790fd66d1697395d8693d1acaa1ea702406a20f109b6fc7bac8db623eca6c06c"
compliance:
  cron: "* * * * *"
  specs:
    - k8s-nsa-1.0
    - k8s-pss-baseline-0.1
    - k8s-pss-restricted-0.1
    - k8s-cis-1.23
```

Step 17 applies the namespace, then fetches the chart and checks its SHA-256
against the repository index and against the pinned value before the install.

```bash
kubectl apply -f trivy-ns.yaml
```

<!-- gate: output -->
```text
namespace/p18-11-trivy created
```

```bash
chart_fetch https://aquasecurity.github.io/helm-charts/ trivy-operator 0.38.1 9c1de16f159bb9e1fca820b43cd7c5b1475fa869c2ce90541db0e747e8a4c674
```

<!-- gate: output -->
```text
trivy-operator-0.38.1.tgz: OK
trivy-operator-0.38.1.tgz: OK
```

```bash
helm upgrade --install trivy ./trivy-operator-0.38.1.tgz --namespace p18-11-trivy -f trivy-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
```

<!-- gate: output -->
```text
NAME: trivy
NAMESPACE: p18-11-trivy
STATUS: deployed
REVISION: 1
```

```bash
kubectl -n p18-11-trivy get deploy
```

<!-- gate: output -->
```text
NAME                   READY   UP-TO-DATE   AVAILABLE   AGE
trivy-trivy-operator   1/1     1            1           14s
```

The chart's default values also turn the compliance scanner on, so 05.08
turns it off. The [ClusterComplianceReport reference][r2] describes the
resource and its status fields.

The operator reads every workload to build its reports, so its ServiceAccount
is the first thing to check. The next check asks the API server what that
ServiceAccount may do. It does not read the chart's RBAC. It shows what the
cluster grants, which is the thing that matters at review time.

```bash
SA=$(kubectl -n p18-11-trivy get sa -o name | grep operator | head -1 | cut -d/ -f2)
```

```bash
for v in get list; do echo "$v secrets in every namespace: $(kubectl auth can-i $v secrets --all-namespaces --as=system:serviceaccount:p18-11-trivy:$SA)"; done
```

<!-- gate: output -->
```text
get secrets in every namespace: yes
list secrets in every namespace: no
```

```bash
echo "create pods in kube-system: $(kubectl auth can-i create pods -n kube-system --as=system:serviceaccount:p18-11-trivy:$SA)"
```

<!-- gate: output -->
```text
create pods in kube-system: no
```

Reading secrets is a finding in its own right. This operator can `get` a
secret by name in every namespace. It cannot `list` secrets, so it cannot
discover their names by itself, but a name it already knows is readable. A
compliance tool that can read secrets belongs on the review list, with the
reason it needs that right written beside it. The operator cannot create Pods
in `kube-system`, which is the namespace a compliance tool should be least
able to change.

With the operator running, the reports fill in once it has scanned the
workloads. The lab's `wait_compliance` helper prints how many reports it
found.

```bash
wait_compliance
```

<!-- gate: output -->
```text
config audit reports: 12, controls in the NSA report: 27
```

```bash
kubectl get clustercompliancereport
```

<!-- gate: output -->
```text
NAME                     AGE
k8s-cis-1.23             59s
k8s-nsa-1.0              59s
k8s-pss-baseline-0.1     59s
k8s-pss-restricted-0.1   59s
```

Four reports, one per spec: the CIS benchmark spec `k8s-cis-1.23`, the NSA
spec `k8s-nsa-1.0`, and the Pod Security Standards specs
`k8s-pss-baseline-0.1` and `k8s-pss-restricted-0.1`. The jq filter below
counts the controls in each report and the ones with a failure count above
zero. It also prints the status keys, which show where the summary lives.

```bash
kubectl get clustercompliancereport -o json | jq -r '.items[]|"\(.metadata.name): controls \((.status.summaryReport.controlCheck//[])|length), failing controls \([(.status.summaryReport.controlCheck//[])[]|select((.totalFail//0)>0)]|length), status keys \(.status|keys|join(","))"'
```

<!-- gate: output -->
```text
k8s-cis-1.23: controls 116, failing controls 13, status keys summary,summaryReport,updateTimestamp
k8s-nsa-1.0: controls 27, failing controls 8, status keys summary,summaryReport,updateTimestamp
k8s-pss-baseline-0.1: controls 11, failing controls 3, status keys summary,summaryReport,updateTimestamp
k8s-pss-restricted-0.1: controls 17, failing controls 3, status keys summary,summaryReport,updateTimestamp
```

The summary sits at `status.summaryReport.controlCheck`. Each entry has an
`id`, a `name`, a `severity` and a `totalFail`. A control marked `(Manual)`
has no checks behind it, which the reference above also says, and its
`totalFail` is `null` in this lab, not `0`. Read `null` as "not evaluated",
and do not add it to the pass count.

```bash
kubectl get clustercompliancereport k8s-nsa-1.0 -o json | jq -r '.status.summaryReport.controlCheck[]|"\(.id) \(.name) severity=\(.severity) totalFail=\(.totalFail)"' | head -30
```

<!-- gate: output -->
```text
1.0 Non-root containers severity=MEDIUM totalFail=8
1.1 Immutable container file systems severity=LOW totalFail=7
1.2 Preventing privileged containers severity=HIGH totalFail=1
1.3 Share containers process namespaces severity=HIGH totalFail=0
1.4 Share host process namespaces severity=HIGH totalFail=6
1.5 Use the host network severity=HIGH totalFail=0
1.6 Run with root privileges or with root group membership severity=LOW totalFail=0
1.7 Restricts escalation to root privileges severity=MEDIUM totalFail=7
1.8 Sets the SELinux context of the container severity=MEDIUM totalFail=0
1.9 Restrict a container's access to resources with AppArmor severity=MEDIUM totalFail=4
1.10 Sets the seccomp profile used to sandbox containers. severity=LOW totalFail=4
1.11 Protecting Pod service account tokens severity=MEDIUM totalFail=0
1.12 Namespace kube-system should not be used by users severity=MEDIUM totalFail=4
2.0 Pod and/or namespace Selectors usage severity=MEDIUM totalFail=0
3.0 Use CNI plugin that supports NetworkPolicy API (Manual) severity=CRITICAL totalFail=null
4.0 Use ResourceQuota policies to limit resources severity=MEDIUM totalFail=0
4.1 Use LimitRange policies to limit resources severity=MEDIUM totalFail=0
5.0 Control plan disable insecure port (Manual) severity=CRITICAL totalFail=null
5.1 Encrypt etcd communication severity=CRITICAL totalFail=0
6.0 Ensure kube config file permission (Manual) severity=CRITICAL totalFail=null
6.1 Check that encryption resource has been set severity=CRITICAL totalFail=0
6.2 Check encryption provider severity=CRITICAL totalFail=0
7.0 Make sure anonymous-auth is unset severity=CRITICAL totalFail=0
7.1 Make sure -authorization-mode=RBAC severity=CRITICAL totalFail=0
8.0 Audit policy is configure (Manual) severity=HIGH totalFail=null
8.1 Audit log path is configure severity=MEDIUM totalFail=0
8.2 Audit log aging severity=MEDIUM totalFail=0
```

The NSA report shows the difference between a finding and a gap. Control 1.2,
preventing privileged containers, has a failure count of 1. Controls 3.0, 5.0,
6.0 and 8.0 have no count at all, because they are manual. A `0` is a count,
and a `null` means no count was computed. A `0` can still hide a check that
never ran, as the CIS report below shows.

The CIS report is named `k8s-cis-1.23`. That is the name of Trivy's spec, and
it is not the benchmark version that kube-bench runs in [05.06][r3], which is
`cis-1.12`. The two numberings disagree about the same control. In the 1.23
spec, control 1.2.16 is the NodeRestriction admission plugin. In the 1.12
numbering that kube-bench prints, 1.2.16 is `--audit-log-path`. Check which
numbering a report uses before you match a control to a finding.

```bash
kubectl get clustercompliancereport k8s-cis-1.23 -o json | jq -r '.status.summaryReport.controlCheck as $c|"controls: \($c|length), with a failure count: \([$c[]|select(.totalFail!=null)]|length), without: \([$c[]|select(.totalFail==null)]|length)"'
```

<!-- gate: output -->
```text
controls: 116, with a failure count: 108, without: 8
```

```bash
kubectl get clustercompliancereport k8s-cis-1.23 -o json | jq -r '.status.summaryReport.controlCheck[]|select(.id|test("^(1.1.1|1.2.16|4.1.1|5.2.2|5.2.6)$"))|"\(.id) \(.name) totalFail=\(.totalFail)"'
```

<!-- gate: output -->
```text
1.1.1 Ensure that the API server pod specification file permissions are set to 600 or more restrictive totalFail=0
1.2.16 Ensure that the admission control plugin NodeRestriction is set totalFail=0
4.1.1 Ensure that the kubelet service file permissions are set to 600 or more restrictive totalFail=0
5.2.2 Minimize the admission of privileged containers totalFail=1
5.2.6 Minimize the admission of containers with allowPrivilegeEscalation totalFail=7
```

The node-file checks show a zero that means nothing. With the node collector
off, nothing reads the files on the node. Control 1.1.1 (the API server pod
manifest) and control 4.1.1 (the kubelet service file) both report
`totalFail=0`. kube-bench, on the node itself, FAILs 4.1.1. A zero is not a
pass. It only says that the operator did not check, and the report does not
say so. Treat any node-file control in this report as not evaluated until a
tool that reads the node has run it.

#### Prowler's Kubernetes provider

Prowler is another reader of the API. Its Kubernetes provider reads the API
with a kubeconfig, and it checks the CIS benchmark through its own compliance
framework. [Chapter 14.17][r4] runs Prowler against an AWS account with a
read-only role. This section runs the same tool against a cluster, with a
read-only ServiceAccount of its own.

The lab's Prowler ServiceAccount lives in its own namespace, `p18-11-prowler`.
Its ClusterRole, `p18-11-prowler-read`, mirrors the one upstream ships for
Prowler's in-cluster Job. It grants `get`, `list` and `watch` on pods,
configmaps, nodes and namespaces, and on the RBAC objects:
clusterrolebindings, rolebindings, clusterroles and roles. The [upstream
role][r5] lists the same resources.

```yaml
# prowler.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-prowler
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: prowler
  namespace: p18-11-prowler
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p18-11-prowler-read
rules:
  - apiGroups: [""]
    resources: ["pods", "configmaps", "nodes", "namespaces"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["clusterrolebindings", "rolebindings", "clusterroles", "roles"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p18-11-prowler-read
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p18-11-prowler-read
subjects:
  - kind: ServiceAccount
    name: prowler
    namespace: p18-11-prowler
```

Step 21 applies it, and then asks the API server what the ServiceAccount may
do.

```bash
kubectl apply -f prowler.yaml
```

<!-- gate: output -->
```text
namespace/p18-11-prowler created
serviceaccount/prowler created
clusterrole.rbac.authorization.k8s.io/p18-11-prowler-read created
clusterrolebinding.rbac.authorization.k8s.io/p18-11-prowler-read created
```

```bash
for v in get; do echo "$v secrets as prowler: $(kubectl auth can-i $v secrets --all-namespaces --as=system:serviceaccount:p18-11-prowler:prowler)"; done
```

<!-- gate: output -->
```text
get secrets as prowler: no
```

```bash
echo "list pods as prowler: $(kubectl auth can-i list pods --all-namespaces --as=system:serviceaccount:p18-11-prowler:prowler)"
```

<!-- gate: output -->
```text
list pods as prowler: yes
```

Prowler's ServiceAccount cannot read secrets, and it can list pods. Run the
same checks again after any change to the role.

Upstream's Job mounts host directories, read-only, so Prowler can see some
node files. The lab does not mount them. It runs Prowler from a container, not
as a Job in the cluster. The [Prowler Kubernetes guide][r6] describes the
provider, and the [upstream Job][r7] shows the host mounts. Without them, the
node-file checks cannot run, and Prowler marks them manual, as it does for
1.1.1 and 4.1.1.

The scan runs the CIS framework for version 1.12. The image is
`prowlercloud/prowler:5.54.0`, pinned by its manifest-list digest
`sha256:33862a34842c21148baf27eb8c011df5af1c2c905417548c386cf5d3a3d25256`.
Before the scan, the lab asks the API server for a token for the `prowler`
ServiceAccount that lasts 20 minutes, and writes a kubeconfig that holds only
that token and the cluster's CA. It does not print any of this. The block
uses two variables that the script sets near its top: `work`, the scratch
directory that the script made and changed into, and `PROWLER_IMAGE`, the
digest-pinned image above. The block is the script's own, as it runs.

```bash
work=$(mktemp -d) && cd "$work"
PROWLER_IMAGE='docker.io/prowlercloud/prowler@sha256:33862a34842c21148baf27eb8c011df5af1c2c905417548c386cf5d3a3d25256'
mkdir -p pw pw-out && chmod 777 pw-out
TOKEN=$(kubectl -n p18-11-prowler create token prowler --duration=20m)
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > pw/ca.crt
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
PW_KUBECONFIG="$work/pw/kubeconfig"
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-cluster kind --server="$SERVER" --certificate-authority=pw/ca.crt --embed-certs=true >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-credentials prowler --token="$TOKEN" >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config set-context kind --cluster=kind --user=prowler >/dev/null
KUBECONFIG="$PW_KUBECONFIG" kubectl config use-context kind >/dev/null
chmod 644 pw/kubeconfig
unset TOKEN
```

The first line is for a reader who pastes the block alone. The script itself
sets `work` once, at the start, and every other block of the lab runs in that
directory.

The container runs on the host network, which the lab uses to reach the kind
cluster's API server. It drops every capability, has a read-only root
filesystem and sets `no-new-privileges`. The kubeconfig is mounted read-only.
The lab makes the output directory world-writable, because the container runs
as the image's own user, and makes the kubeconfig world-readable. Both are
acceptable on a throwaway runner and are not a pattern to copy to a shared
host. `timeout 900` stops the run after 15 minutes, and `-b` hides the banner.

```bash
timeout 900 docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp \
  -v "$work/pw:/pw:ro" -v "$work/pw-out:/out" "$PROWLER_IMAGE" \
  kubernetes --kubeconfig-file /pw/kubeconfig --compliance cis_1.12_kubernetes -M csv json-ocsf -o /out -b > prowler.out 2> prowler.err; echo "prowler exit=$?"
```

<!-- gate: output -->
```text
prowler exit=3
```

```bash
head -n 6 prowler.err | cut -c1-200
```

That command printed nothing, so stderr held no warnings in the lab run. The
standard output ends with the compliance summary.

```bash
tail -n 30 prowler.out
```

<!-- gate: output -->
```text
│ kubernetes │ scheduler         │ FAIL (1)  │          0 │      0 │        1 │     0 │       0 │
╰────────────┴───────────────────┴───────────┴────────────┴────────┴──────────┴───────┴─────────╯
* You only see here those services that contains resources.

Detailed results are in:
 - JSON-OCSF: /out/prowler-output-kind-20261211004104.ocsf.json
 - CSV: /out/prowler-output-kind-20261211004104.csv

Compliance Status of CIS_1.12_KUBERNETES Framework:
╭──────────────────┬───────────────────┬────────────────╮
│ 16.05% (83) FAIL │ 83.95% (434) PASS │ 0.0% (0) MUTED │
╰──────────────────┴───────────────────┴────────────────╯

Framework CIS_1.12_KUBERNETES Results:
╭────────────┬────────────────────────────┬───────────┬───────────┬─────────╮
│ Provider   │ Section                    │ Level 1   │ Level 2   │   Muted │
├────────────┼────────────────────────────┼───────────┼───────────┼─────────┤
│ Kubernetes │ 1 Control Plane Components │ FAIL(14)  │ FAIL(2)   │       0 │
├────────────┼────────────────────────────┼───────────┼───────────┼─────────┤
│ Kubernetes │ 2 etcd                     │ PASS(6)   │ PASS(0)   │       0 │
├────────────┼────────────────────────────┼───────────┼───────────┼─────────┤
│ Kubernetes │ 4 Worker Nodes             │ FAIL(1)   │ PASS(0)   │       0 │
├────────────┼────────────────────────────┼───────────┼───────────┼─────────┤
│ Kubernetes │ 5 Policies                 │ FAIL(61)  │ FAIL(5)   │       0 │
╰────────────┴────────────────────────────┴───────────┴───────────┴─────────╯
* Only sections containing results appear.

Detailed results of CIS_1.12_KUBERNETES are in:
 - CSV: /out/compliance/prowler-output-kind-20261211004104_cis_1.12_kubernetes.csv
```

The exit code is 3, which Prowler uses when one or more checks fail. The `-z`
flag (`--ignore-exit-code-3`) turns that into 0. The lab does not pass it, so
a run with failures returns a non-zero code, and a gate can act on it. Read
the [Prowler flags][r8] for the release you pin.

The compliance panel above counts 83 FAIL and 434 PASS, which add to 517.
That is more than the 131 requirements of the framework, so the panel counts
individual results and not requirements. Step 23 counts by requirement.

The output directory holds the CSV, the OCSF JSON and a CSV for the CIS
framework. The next commands read the framework's CSV, count the requirements
and group them by status. The lab's `pw-status.py` reduces the CSV to one line
per requirement ID, with FAIL if any result for it failed.

```bash
find pw-out -type f | sed "s#^pw-out/##" | sed 's/[0-9]\{14\}/<time>/' | sort
```

<!-- gate: output -->
```text
compliance/prowler-output-kind-<time>_cis_1.12_kubernetes.csv
prowler-output-kind-<time>.csv
prowler-output-kind-<time>.ocsf.json
```

```bash
wc -l < pw-status.txt | xargs echo "CIS requirements Prowler reports on:"
```

<!-- gate: output -->
```text
CIS requirements Prowler reports on: 131
```

```bash
awk '{print $2}' pw-status.txt | sort | uniq -c
```

<!-- gate: output -->
```text
     31 FAIL
     62 MANUAL
     38 PASS
```

```bash
grep -h -o 'posture for Kubernetes v[0-9.]* - v[0-9.]*' "$PW_CSV" | sort -u
```

<!-- gate: output -->
```text
posture for Kubernetes v1.32 - v1.34
```

The CIS 1.12 framework has 131 requirements in this run. Of them, 38 PASS, 31
FAIL and 62 MANUAL. The CSV labels the framework's posture as covering
Kubernetes v1.32 to v1.34, and the cluster ran v1.37.0, so check that range
against the version of the cluster you run.

The node-file check 4.1.1, which the operator's report showed as
`totalFail=0`, is the case to read here. `kb_status` and `pw_status` are lab
functions that read one check's status from kube-bench's JSON and from
Prowler's reduced CSV. kube-bench FAILs the check because it reads the file on
the node. Prowler cannot read it and marks it manual.

```bash
echo "kube-bench 4.1.1: $(kb_status 4.1.1), prowler 4.1.1: $(pw_status 4.1.1)"
```

<!-- gate: output -->
```text
kube-bench 4.1.1: FAIL, prowler 4.1.1: MANUAL
```

#### The same control across the scanners

Each tool answers a different question. kube-bench runs on the node and reads
its files and process flags. In this lab only kube-bench reads the node's
files. Kubescape, Trivy and Prowler read the API, so they can name the objects
that break a control. They mark the node-file checks skipped or manual. Run
more than one tool to learn where each one is blind, not to get a bigger
count. The counts below come from different check sets, so they do not add up
across tools.

The privileged containers check is the first control to compare. In
`kube-system` it is 5.2.2 in kube-bench and in Prowler's CIS 1.12 framework.
Kubescape's C-0057 and Trivy's NSA control 1.2 both name the `kube-proxy`
DaemonSet, and so does the Trivy Operator's config audit. The command matches
the config audit check with a pattern that accepts both `KSV017` and
`KSV-0017`. Prowler's check FAILs on the same control, and this output does
not show the object it names. kube-bench prints WARN and names no Pod.

The transcript runs these as separate commands, with the same `kb_status` and
`pw_status` functions as above.

```bash
echo "kube-bench 5.2.2: $(kb_status 5.2.2), prowler 5.2.2: $(pw_status 5.2.2)"
```

<!-- gate: output -->
```text
kube-bench 5.2.2: WARN, prowler 5.2.2: FAIL
```

```bash
echo "kubescape C-0057 failed resources in kube-system:"
```

<!-- gate: output -->
```text
kubescape C-0057 failed resources in kube-system:
```

```bash
jq -r '.results[]|select(.controls[]?|select(.controlID=="C-0057" and .status.status=="failed"))|.resourceID' ks-cis.json | awk -F/ '{print $(NF-2) "/" $(NF-1) "/" $NF}' | grep '^kube-system/' | sort
```

<!-- gate: output -->
```text
kube-system/DaemonSet/kube-proxy
```

```bash
echo "trivy k8s, Privileged Containers, in the NSA spec:"
```

<!-- gate: output -->
```text
trivy k8s, Privileged Containers, in the NSA spec:
```

```bash
jq -r '.Results[]|select(.ID=="1.2")|.Results[]?|.Target' trivy-nsa.json | sort
```

<!-- gate: output -->
```text
DaemonSet/kube-proxy
```

```bash
echo "trivy operator config audit, KSV017 failing, in kube-system:"
```

<!-- gate: output -->
```text
trivy operator config audit, KSV017 failing, in kube-system:
```

```bash
kubectl get configauditreports -n kube-system -o json | jq -r '.items[]|select(.report.checks[]?|select((.checkID|test("KSV-?0*17$")) and .success==false))|"\(.metadata.labels["trivy-operator.resource.kind"])/\(.metadata.labels["trivy-operator.resource.name"])"' | sort -u
```

<!-- gate: output -->
```text
DaemonSet/kube-proxy
```

Kubescape, Trivy and the Trivy Operator name the same object, the
`kube-proxy` DaemonSet. That is a finding for review, not a verdict that the
DaemonSet is broken. The verdict depends on the tool. kube-bench calls the
check a warning and asks a person to decide. Kubescape, Trivy and the
operator call the DaemonSet a failure, and Prowler FAILs the control. Pick
the verdict your review will accept, and write the reason beside it.

The section totals show where the tools differ. Each row is one CIS section.
kube-bench reports pass, fail and warn. Kubescape reports passed, failed and
skipped. Prowler reports pass, fail and manual.

`cis_sections` and `cis_table` are lab functions that read each tool's saved
output. The first totals each tool's statuses per CIS section. The second looks
up ten controls by ID in all three.

```bash
cis_sections
```

<!-- gate: output -->
```text
section  kube-bench pass/fail/warn    kubescape passed/failed/skipped    prowler pass/fail/manual
1        39/10/11                     22/16/22                           21/16/23
2        7/0/0                        7/0/0                              6/0/1
3        0/0/5                        1/1/3                              0/0/5
4        17/2/6                       0/1/24                             5/1/19
5        5/0/29                       3/27/4                             6/14/14
```

Section 1 is the control plane. Kubescape skips 22 of its controls and
kube-bench warns on 11, which shows that a skip and a warning are different.
Section 4 is the worker node. Kubescape skips 24 of its 25 controls there,
because they read node files it did not scan. Section 5 is the Kubernetes
policies. Here kube-bench warns on 29 controls and checks none of them
automatically. The policy controls are a review, whichever tool reports them.

The control-by-control view shows the same gap, row by row.

```bash
cis_table
```

<!-- gate: output -->
```text
CIS      kube-bench  kubescape   prowler   control
1.1.1    PASS        skipped     MANUAL    API server pod specification file permissions
1.1.12   FAIL        skipped     MANUAL    etcd data directory ownership
1.2.15   FAIL        failed      FAIL      API server --profiling is false
1.2.16   FAIL        failed      FAIL      API server --audit-log-path is set
4.1.1    FAIL        skipped     MANUAL    kubelet service file permissions
4.1.9    FAIL        skipped     MANUAL    kubelet config file permissions
5.1.6    WARN        failed      MANUAL    service account tokens mounted only where necessary
5.2.2    WARN        failed      FAIL      privileged containers
5.2.7    WARN        failed      PASS      root containers
5.3.2    WARN        failed      MANUAL    every namespace has a NetworkPolicy
```

Read the table by row, not by column. Control 4.1.1 is FAIL in kube-bench,
skipped in Kubescape and MANUAL in Prowler. The Trivy Operator's CIS report,
earlier in this part, reads `totalFail=0` for the same control. Only the node
tool has checked the node, so only its FAIL is a result. Control 1.1.1 is a
PASS in kube-bench and MANUAL or skipped in the other two. A PASS from the one
tool that read the file is the only evidence for it in this lab.

Two rules follow from the table. First, the API-only tools cannot judge node
files, and the lab's gates should say so instead of counting the skips as
passes. Second, a warning and a manual check both mean a person has to decide,
and neither is a pass. Write that decision into the review record.

The NSA and Pod Security reports from Trivy and the CIS framework from Prowler
are not the same check set. Use the table to find where two tools disagree,
and then read the object each tool names before you decide which is right.

Keep the tools' versions in the record too. The guide pins kube-bench
[v0.16.0][r9], Kubescape [v4.0.21][r10], Trivy [0.76.1][r11] and the Trivy
Operator chart 0.38.1. Prowler is [5.54.0][r12]. A result from one release is
not a result from another, and the counts above change when a benchmark or a
check changes.

Each report is one input to a review. The record of which tool was blind to
which control belongs with the reports, so the reviewer can see the gaps as
well as the results.

[r1]: ../05-security/08-audit-detection-and-incident-response.md
[r2]: https://aquasecurity.github.io/trivy-operator/latest/docs/crds/clustercompliance-report/
[r3]: ../05-security/06-control-plane-and-node-hardening.md
[r4]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[r5]: https://github.com/prowler-cloud/prowler/blob/5.54.0/kubernetes/prowler-role.yaml
[r6]: https://docs.prowler.com/user-guide/providers/kubernetes/getting-started-k8s
[r7]: https://github.com/prowler-cloud/prowler/blob/5.54.0/kubernetes/job.yaml
[r8]: https://github.com/prowler-cloud/prowler/blob/5.54.0/prowler/lib/cli/parser.py
[r9]: https://github.com/aquasecurity/kube-bench/releases/tag/v0.16.0
[r10]: https://github.com/kubescape/kubescape/releases/tag/v4.0.21
[r11]: https://github.com/aquasecurity/trivy/releases/tag/v0.76.1
[r12]: https://github.com/prowler-cloud/prowler/releases/tag/5.54.0

### Part 3: policy reports as evidence

Parts 1 and 2 ran scanners from outside the cluster and kept their output as
files. A policy engine works from inside. It checks objects as they are
created or changed, and it writes what it found into report objects that
stay in the cluster. This part installs the engine, records the controls
each policy supports, and reads the reports back.

The engine is Kyverno. The lab installs chart 3.9.2, which carries Kyverno
v1.19.2. The chart's repository index publishes a digest for each chart
([index.yaml](https://kyverno.github.io/kyverno/index.yaml)), and the lab
checks the downloaded tarball against that digest and against one pinned in
the script before it installs. `chart_fetch` is the script's helper for that.
It takes the repository URL, chart name, version and pinned hash, and pulls
with `helm pull CHART --repo URL`, so no repository is added to your Helm
configuration. It prints `OK` once for each check. If either check fails, the
helper deletes the tarball, so nothing unverified is installed. Like the other
third-party installs in this chapter, Kyverno gets a namespace of its own,
labelled `restricted` first.

```yaml
# kyverno-ns.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-kyverno
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

The values file pins the five images the chart runs by digest, so a tag
cannot change under the install, and turns off the controllers this lab does
not use. The tag comes first in each value and the digest follows it. The
comment names the image.

```yaml
# kyverno-values.yaml
admissionController:
  replicas: 1
  initContainer:
    image:
      tag: "v1.19.2@sha256:27f3cc52e628559b56d08363b85316819802086c9808606914f7805a244148f4"  # kyvernopre
  container:
    image:
      tag: "v1.19.2@sha256:c8c4dd09e720d2cd7fd24ca73ac28e46651001372f988e0cba3f2f612f04b955"  # kyverno
reportsController:
  replicas: 1
  image:
    tag: "v1.19.2@sha256:5fb6d3e738050dbce84f60ecabaede7665fbe0578d07c1e8c912443b035e79c3"  # reports-controller
backgroundController:
  enabled: false
cleanupController:
  enabled: false
crds:
  migration:
    image:
      tag: "v1.19.2@sha256:322ec5044d600930cb3af0e56dc33154a2d1d1fba58f4cadad3f47be7e78b11c"  # kyverno-cli
webhooksCleanup:
  image:
    tag: "v1.19.2@sha256:02600428e7c956e222f4376413525866ed9fec28e6bcb1222774ce6bf5fc904a"  # readiness-checker
features:
  generateValidatingAdmissionPolicy:
    enabled: false
  validatingAdmissionPolicyReports:
    enabled: false
```

Step 27 applies the namespace, fetches the chart and installs it. The install
waits for the Deployments to become ready.

```bash
kubectl apply -f kyverno-ns.yaml
```

<!-- gate: output -->
```
namespace/p18-11-kyverno created
```

```bash
chart_fetch https://kyverno.github.io/kyverno/ kyverno 3.9.2 f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
```

<!-- gate: output -->
```
kyverno-3.9.2.tgz: OK
kyverno-3.9.2.tgz: OK
```

```bash
helm upgrade --install kyverno ./kyverno-3.9.2.tgz --namespace p18-11-kyverno -f kyverno-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
```

<!-- gate: output -->
```
NAME: kyverno
NAMESPACE: p18-11-kyverno
STATUS: deployed
REVISION: 1
```

```bash
kubectl -n p18-11-kyverno get deploy
```

<!-- gate: output -->
```
NAME                           READY   UP-TO-DATE   AVAILABLE   AGE
kyverno-admission-controller   1/1     1            1           21s
kyverno-reports-controller     1/1     1            1           21s
```

The admission controller enforces the policies. The reports controller writes
the reports, and it also scans existing objects in the background.

#### Policies that name their controls

The lab workload gets its own namespace, labelled `restricted`, with a
default-deny NetworkPolicy and a ServiceAccount that mounts no token. The Pod
Security levels are taught in [05.02](../05-security/02-pod-security.md).

```yaml
# app-ns.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-11-app
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-11-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: app
  namespace: p18-11-app
automountServiceAccountToken: false
```

Step 28 applies it, waits for the namespace's `default` ServiceAccount to
appear, and shows the label.

```bash
kubectl apply -f app-ns.yaml
```

<!-- gate: output -->
```
namespace/p18-11-app created
networkpolicy.networking.k8s.io/default-deny created
serviceaccount/app created
```

```bash
for i in $(seq 1 60); do kubectl -n p18-11-app get serviceaccount default -o name >/dev/null 2>&1 && break; sleep 1; done
```

The loop prints nothing.

```bash
kubectl get ns p18-11-app -L pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```
NAME         STATUS   AGE   ENFORCE
p18-11-app   Active   0s    restricted
```

Four policies come next. Each is a `ClusterPolicy` in `Audit` mode, which
the lab sets on purpose, so a violation is reported and not refused. Each
carries the annotation `security.example/controls`, which lists the control
IDs the policy supports. That annotation name is this guide's own. No
standard defines it, so name yours however you like, but keep it on the
policy and read it with the same script that builds the evidence.

Each policy matches Pods in `p18-11-app` only. That is a scope, and it limits
what a `pass` can mean, as the end of this part and Part 4 say.

```yaml
# policies.yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-no-privileged
  annotations:
    policies.kyverno.io/title: Privileged containers are not admitted
    policies.kyverno.io/category: Pod Security
    policies.kyverno.io/severity: high
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "CIS-1.12:5.2.2 SOC2:CC6.1 SSDF:PW.9"
spec:
  background: true
  rules:
    - name: no-privileged
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "privileged must be false"
        pattern:
          spec:
            containers:
              - =(securityContext):
                  =(privileged): "false"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-run-as-non-root
  annotations:
    policies.kyverno.io/title: Pods run as a non-root user
    policies.kyverno.io/category: Pod Security
    policies.kyverno.io/severity: medium
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "CIS-1.12:5.2.7 SOC2:CC6.1 SSDF:PW.9"
spec:
  background: true
  rules:
    - name: run-as-non-root
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "runAsNonRoot must be true"
        pattern:
          spec:
            securityContext:
              runAsNonRoot: "true"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-approved-registry
  annotations:
    policies.kyverno.io/title: Images come from an approved registry
    policies.kyverno.io/category: Supply Chain
    policies.kyverno.io/severity: high
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "SOC2:CC6.8 SSDF:PW.4"
spec:
  background: true
  rules:
    - name: approved-registry
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "images must come from docker.io/curlimages/"
        pattern:
          spec:
            containers:
              - image: "docker.io/curlimages/*"
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-digest-pinned
  annotations:
    policies.kyverno.io/title: Images are pinned by digest
    policies.kyverno.io/category: Supply Chain
    policies.kyverno.io/severity: medium
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "SOC2:CC8.1 SSDF:PS.2"
spec:
  background: true
  rules:
    - name: digest-pinned
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p18-11-app"]
      validate:
        failureAction: Audit
        message: "images must carry a digest"
        pattern:
          spec:
            containers:
              - image: "*@sha256:*"
```

The four policies and their IDs are:

- `no-privileged`: CIS-1.12:5.2.2, SOC2:CC6.1, SSDF:PW.9
- `run-as-non-root`: CIS-1.12:5.2.7, SOC2:CC6.1, SSDF:PW.9
- `approved-registry`: SOC2:CC6.8, SSDF:PW.4
- `digest-pinned`: SOC2:CC8.1, SSDF:PS.2

`CIS-1.12:5.2.2` names the Benchmark check that the Kubescape framework file
calls `CIS-5.2.2`, "Minimize the admission of privileged containers". The
SOC 2 IDs are AICPA Trust Services criteria. The SSDF IDs are practices in
NIST SP 800-218, version 1.1.

The apply prints a deprecation warning. The 3.9.2 chart still serves
`kyverno.io/v1` `ClusterPolicy` but marks it deprecated in favour of the
`policies.kyverno.io` kinds, and the warning links to the
[migration guide](https://kyverno.io/docs/guides/migration-to-cel/).
[05.07](../05-security/07-admission-control-and-policy-as-code.md) records the
same deprecation. The chapter keeps `ClusterPolicy` because it is the form the
pinned chart serves.

```bash
kubectl apply -f policies.yaml
```

<!-- gate: output -->
```
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
clusterpolicy.kyverno.io/p18-11-no-privileged created
clusterpolicy.kyverno.io/p18-11-run-as-non-root created
clusterpolicy.kyverno.io/p18-11-approved-registry created
clusterpolicy.kyverno.io/p18-11-digest-pinned created
```

The annotation can be read back with a custom column. The value is a
space-separated list, as the output shows.

```bash
kubectl get clusterpolicy -o custom-columns='NAME:.metadata.name,CONTROLS:.metadata.annotations.security\.example/controls'
```

<!-- gate: output -->
```
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
NAME                       CONTROLS
p18-11-approved-registry   SOC2:CC6.8 SSDF:PW.4
p18-11-digest-pinned       SOC2:CC8.1 SSDF:PS.2
p18-11-no-privileged       CIS-1.12:5.2.2 SOC2:CC6.1 SSDF:PW.9
p18-11-run-as-non-root     CIS-1.12:5.2.7 SOC2:CC6.1 SSDF:PW.9
```

The warning appeared on both calls. It is a notice about the kind, not a
failure: the apply still created all four policies.

#### Reports, read and joined

Two Pods go into the restricted namespace. Both carry the security baseline
that [01.01](../01-core-workloads/01-pods.md#baseline) explains field by
field, and both pin their image by digest. `ok` uses an approved registry and
passes every policy. `offlist` uses an image from outside the approved list.
That is deliberate. It is the failure the `approved-registry` policy exists to
catch, and the lab keeps it so that the report has a failure to read.

```yaml
# pods.yaml
apiVersion: v1
kind: Pod
metadata:
  name: ok
  namespace: p18-11-app
  labels:
    app.kubernetes.io/name: ok
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      # curlimages/curl:8.22.0
      image: docker.io/curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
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
---
# DELIBERATE: an image from outside the approved registry list. The Pod
# itself is hardened, so the only policy it fails is approved-registry.
apiVersion: v1
kind: Pod
metadata:
  name: offlist
  namespace: p18-11-app
  labels:
    app.kubernetes.io/name: offlist
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      # registry.k8s.io/pause:3.10.1
      image: registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 8Mi }
        limits: { memory: 16Mi }
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

The curl image's user is `curl_user`, and the Pod sets UID 100 and GID 101,
as [05.06](../05-security/06-control-plane-and-node-hardening.md) does. The
pause image declares 65535:65535, and the second Pod sets the same.

```bash
kubectl apply -f pods.yaml
```

<!-- gate: output -->
```
pod/ok created
pod/offlist created
```

```bash
kubectl -n p18-11-app wait --for=condition=Ready pod/ok pod/offlist --timeout=180s
```

<!-- gate: output -->
```
pod/ok condition met
pod/offlist condition met
```

Kyverno writes its results as `PolicyReport` objects in the
`wgpolicyk8s.io/v1alpha2` group, for namespaced resources. A result is `pass`,
`skip`, `fail`, `warn` or `error`. The reference is
[Kyverno's policy reports page](https://kyverno.io/docs/policy-reports/).
The lab waits for the reports to be written, then counts them.

```bash
wait_reports
```

<!-- gate: output -->
```
results in the PolicyReports: 8
```

```bash
kubectl get policyreport -n p18-11-app -o custom-columns='SCOPE:.scope.name,PASS:.summary.pass,FAIL:.summary.fail,WARN:.summary.warn,ERROR:.summary.error'
```

<!-- gate: output -->
```
SCOPE     PASS   FAIL   WARN   ERROR
ok        4      0      0      0
offlist   3      1      0      0
```

`ok` passes all four results. `offlist` passes three and fails one, the
registry check. The next command reads that failing result, and prints the
policy, rule and severity the report states.

```bash
kubectl get policyreport -n p18-11-app -o json | jq -r '.items[] as $r|$r.results[]?|select(.result=="fail")|"\($r.scope.kind)/\($r.scope.name) policy=\(.policy) rule=\(.rule) result=\(.result) severity=\(.severity // "-")"'
```

<!-- gate: output -->
```
Pod/offlist policy=p18-11-approved-registry rule=approved-registry result=fail severity=high
```

The report names the policy, the rule, the result and the severity. It does
not name a control. Nothing in a result says the failure is CC6.8 or PW.4.
Those IDs live on the policy, so the lab joins the two by policy name. The
join writes `policy-evidence.json`, which holds each policy's name, its
counts and its control IDs. It is a `jq` program over the exported reports
and the policy annotations, and the lab script holds it. The last command
prints one line per policy.

```bash
jq -r '.[]|"\(.policy)  pass=\(.pass) fail=\(.fail)  controls: \(.controls|join(" "))"' policy-evidence.json
```

<!-- gate: output -->
```
p18-11-approved-registry  pass=1 fail=1  controls: SOC2:CC6.8 SSDF:PW.4
p18-11-digest-pinned  pass=2 fail=0  controls: SOC2:CC8.1 SSDF:PS.2
p18-11-no-privileged  pass=2 fail=0  controls: CIS-1.12:5.2.2 SOC2:CC6.1 SSDF:PW.9
p18-11-run-as-non-root  pass=2 fail=0  controls: CIS-1.12:5.2.7 SOC2:CC6.1 SSDF:PW.9
```

The join shows what each policy claims to evidence beside what it reported.
It does not show that the cluster meets those controls, because a passing
count only covers the objects the policy saw, and these policies match two
Pods in one namespace. The join also depends on names. If a policy is
renamed, its annotation and its report stop matching, so check that every
policy has both counts and controls before you rely on the file.

A PolicyReport is an object in the cluster. The reports controller rewrites
it as resources come and go, so a report read today describes the cluster
today, and last month's report is gone unless someone saved it. A report
becomes evidence only once it is exported, with a record of when it was
taken and against which cluster state. Part 4 does that: it packs these
reports into the evidence bundle. The lab files are under
[examples/security-lab](../examples/security-lab/).

### Part 3a: scoping a cardholder-data environment (PCI DSS and HIPAA)

Parts 1 to 3 asked what a cluster is and what its workloads claim. This part
asks a narrower question: which workloads fall under a payment standard, and
does the cluster keep them apart? It is technical scoping. It does not make a
cluster compliant, and it is not an assessment. The programme around it, who
attests, what an assessor reads and the business associate agreements, is the
organisation's own work. That is covered in [14.17][ch14-17] and
[15.12][ch15-12], and this part does not repeat it.

The vocabulary comes from the PCI Security Standards Council's scoping
guidance ([PCI SSC scoping supplement][pci-scoping]). The cardholder data
environment (CDE) is the "people, processes, and technologies that store,
process, or transmit cardholder data or sensitive authentication data". The
supplement calls a system with "connectivity or access to or from the CDE" a
connected-to system, and a connected-to system is in scope although it sits
outside the CDE. A system that segmentation keeps away from the CDE is out of
scope. The supplement gives the intent of segmentation as "to prevent
out-of-scope systems from being able to communicate with systems in the CDE
or impact the security of the CDE". It was written for v3.2, and no newer
edition was read for this part.

The requirements the lab tests are in PCI DSS v4.0.1, which added and deleted
no requirements from v4.0. The standard's PDF sits behind a click-through, so
the wording below is the Council's own SAQ D v4.0 reprint ([SAQ D
v4.0][saq-d]). The four numbers that matter here are:

- 1.3.1: "Inbound traffic to the CDE is restricted as follows: To only traffic
  that is necessary. All other traffic is specifically denied."
- 1.3.2: "Outbound traffic from the CDE is restricted as follows: To only
  traffic that is necessary. All other traffic is specifically denied."
- 1.2.5: "All services, protocols and ports allowed are identified, approved,
  and have a defined business need."
- 12.5.2: "PCI DSS scope is documented and confirmed by the entity at least
  once every 12 months and upon significant change to the in-scope
  environment."

The lab's scope steps are in their own script,
[`labs/18-11-scope.sh`](../examples/security-lab/labs/18-11-scope.sh), which
the transcript records as steps 33a to 33j. They sit at the end of the
transcript, after step 43, though this part places them between steps 33 and
34. The script installs Kyverno the same way Part 3 does, with the same chart
and the same image digests. The script builds its Pods, Services and
NetworkPolicies from a few lines each, and most of that is already in the guide.
This part shows only what is new, and says where the rest is taught. The lab's
two debug policies are shown in full.

#### Scope as labels, and a policy that holds them

Scope starts as a fact about a namespace. The lab records it as one label,
`scope.example/pci`, with one value per namespace: `cde`, `connected` or
`out-of-scope`. A label is only a claim until something reads it. The lab
creates three namespaces, all at the `restricted` level with a ServiceAccount
that mounts no token, as `app-ns.yaml` does in Part 3
([05.02](../05-security/02-pod-security.md) teaches the labels). The one new
line on each is the scope label. This is the cardholder-data namespace, as a
fragment. The other two differ in the name and in the value, `connected` or
`out-of-scope`.

```yaml
# scope-ns.yaml, the metadata of the cardholder-data namespace. A fragment.
metadata:
  name: p18-11-cde
  labels:
    scope.example/pci: cde
    # ... and the six pod-security.kubernetes.io labels at restricted, as in Part 3
```

One command shows the label and the level on all three:

```bash
kubectl get ns p18-11-cde p18-11-conn p18-11-out -L scope.example/pci,pod-security.kubernetes.io/enforce
```

<!-- gate: output -->
```text
NAME          STATUS   AGE   PCI            ENFORCE
p18-11-cde    Active   0s    cde            restricted
p18-11-conn   Active   0s    connected      restricted
p18-11-out    Active   0s    out-of-scope   restricted
```

The policy is a ClusterPolicy named `p18-11-scope-label`, in Enforce, with the
`security.example/controls` annotation from Part 3. Its `match` selects Pods
in any namespace that has the scope label at all. Its rule reads that
namespace's label with an API call, because Kyverno's variables page does not
document `request.namespaceObject`, and denies a Pod whose own label is
missing or differs from that value.

The policy's `spec` follows. It is a fragment, not a manifest to apply. The
ClusterPolicy around it is in the script, under step 33d, and carries the
annotations of Part 3: a title, a category, a severity,
`pod-policies.kyverno.io/autogen-controllers: none` and
`security.example/controls`, here `PCI-DSS-4.0:12.5.2 PCI-DSS-4.0:1.2.5
HIPAA:164.312(a)(1)`.

```yaml
# scope-policy.yaml, the spec of the ClusterPolicy
spec:
  background: false
  rules:
    - name: pod-scope-matches-namespace
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaceSelector:
                matchExpressions:
                  - key: scope.example/pci
                    operator: Exists
      context:
        - name: nsscope
          apiCall:
            urlPath: "/api/v1/namespaces/{{ request.namespace }}"
            jmesPath: "metadata.labels.\"scope.example/pci\""
      validate:
        failureAction: Enforce
        message: "this namespace is in scope as '{{ nsscope }}': the Pod must carry the label scope.example/pci with the same value"
        deny:
          conditions:
            all:
              - key: "{{ request.object.metadata.labels.\"scope.example/pci\" || 'missing' }}"
                operator: NotEquals
                value: "{{ nsscope }}"
```

Applying it prints Kyverno's deprecation warning for the ClusterPolicy kind.
[05.07][ch05-07] covers the same migration, and the lab still uses
ClusterPolicy, as Part 3 does.

```bash
kubectl apply -f scope-policy.yaml
```

<!-- gate: output -->
```text
Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/
clusterpolicy.kyverno.io/p18-11-scope-label created
```

The workloads are four Pods named `vault`, `pay`, `gateway` and `shop`, each
with a Service. Each is the
[security baseline](../01-core-workloads/01-pods.md#baseline) with BusyBox
`httpd` on ports 8080 and 9090, serving its own name, and each takes its scope
label from its namespace. The image is pinned by digest. The Pod below is a
fragment: only the lines that differ between the four are shown, and the rest
is the baseline, as in the script. `vault` is also in `p18-11-cde`. `gateway`
is in `p18-11-conn` with the value `connected`, and `shop` is in `p18-11-out`
with `out-of-scope`. Each Service selects its Pod by the `app` label and
exposes ports 8080 (`web`) and 9090 (`admin`).

```yaml
# workloads.yaml, the pay Pod. A fragment, not a manifest: the baseline is not repeated.
metadata:
  name: pay
  namespace: p18-11-cde
  labels:
    app: pay
    scope.example/pci: cde
spec:
  # ... the baseline securityContext, resources and volumes of 01.01
  containers:
    - name: app
      command: ["sh", "-c", "echo pay > /www/index.html; httpd -p 8080 -h /www; exec httpd -f -p 9090 -h /www"]
      # ... the baseline container securityContext
```

The lab first tries three Pods that should be refused. Each is this Pod under
another name, with a different label: none in `cde`, the value `out-of-scope`
in `cde`, and the `cde` value in `out-of-scope`. The first refusal, for a Pod
with no label, is the one below. The second gave the same message. The third
differs only in the Pod name, its namespace and the value it names.

```bash
kubectl apply -f refuse-nolabel.yaml
```

<!-- gate: output -->
```text
Error from server: error when creating "refuse-nolabel.yaml": admission webhook "validate.kyverno.svc-fail" denied the request: 

resource Pod/p18-11-cde/nolabel was blocked due to the following policies 

p18-11-scope-label:
  pod-scope-matches-namespace: 'this namespace is in scope as ''cde'': the Pod must carry the label scope.example/pci with the same value'
```

After the three refusals, no Pod in the cluster carries the label:

```bash
kubectl get pods -A -l scope.example/pci
```

<!-- gate: output -->
```text
No resources found
```

The same label on the right namespace is admitted. The lab then applies
`workloads.yaml`, and all four Pods and their Services are created:

```bash
kubectl get pods -A -l 'scope.example/pci' -L scope.example/pci --no-headers | awk '{print $1, $2, $3, $4, $NF}'
```

<!-- gate: output -->
```text
p18-11-cde pay 1/1 Running cde
p18-11-cde vault 1/1 Running cde
p18-11-conn gateway 1/1 Running connected
p18-11-out shop 1/1 Running out-of-scope
```

One limit to know. The policy matches Pods only. Its annotation
`pod-policies.kyverno.io/autogen-controllers: none` turns off Kyverno's
automatic rules for Pod controllers. So a Deployment is not tested here. A
Deployment's refusal would show on its ReplicaSet, when the ReplicaSet tries
to create the Pods. The lab did not run that case.

A second limit is where the policy stops. It looks at Pods in namespaces that
already carry `scope.example/pci`. A namespace with no label is invisible to
it, so a cardholder-data workload in a new, unlabelled namespace is admitted.
Anyone who can edit a namespace's label can also move it out of scope. The
scope label on a namespace is a claim, and the policy does not make it true.
The usual closing controls are RBAC on namespace updates, and a second policy
that requires the label on every namespace and refuses changes to it. The lab
ran neither.

#### The matrix

A label is not a boundary. The matrix is the test of the boundary: a list of
flows that the design allows or refuses, each with the PCI DSS requirement it
is evidence for. The file is `matrix.psv`. It holds one flow per line, with
five bar-separated fields: source, destination, port, expected answer and
requirement. The lab uses these eleven rows:

```text
shop|gateway|8080|ALLOW|-
shop|pay|8080|DENY|1.3.1
shop|vault|8080|DENY|1.3.1
gateway|pay|8080|ALLOW|1.3.1
gateway|pay|9090|DENY|1.3.1
gateway|vault|8080|DENY|1.3.1
pay|vault|8080|ALLOW|1.2.5
pay|vault|9090|DENY|1.2.5
pay|gateway|8080|DENY|1.3.2
pay|shop|8080|DENY|1.3.2
vault|pay|8080|DENY|1.3.2
```

Each row is one probe. The script's `probe` function runs `wget -T 3` in the
source Pod with `kubectl exec`, against the destination's Service. The answer
is ALLOW when the page comes back, and DENY when the connection times out,
which is what a dropped packet looks like. A failed name lookup gives DNS-FAIL
and anything else gives ERROR. The probe reads wget's own exit status from
the Pod, so a failure of `kubectl exec` itself has no status and is an ERROR
too. Neither is an answer, so a probe that breaks counts as a mismatch and can
never pass as a DENY. The `matrix` function
prints one row per flow and returns a non-zero exit code when any row differs
from its expected answer.

On the flat cluster, before any policy existed, the matrix ran as step 33f.
Eight of the eleven flows failed, and each one failed because a flow that
should have been refused was open:

```bash
matrix matrix.psv
```

<!-- gate: output -->
```text
from     to       port  expected observed result PCI DSS 4.0
shop     gateway  8080  ALLOW    ALLOW    ok     -
shop     pay      8080  DENY     ALLOW    FAIL   1.3.1
shop     vault    8080  DENY     ALLOW    FAIL   1.3.1
gateway  pay      8080  ALLOW    ALLOW    ok     1.3.1
gateway  pay      9090  DENY     ALLOW    FAIL   1.3.1
gateway  vault    8080  DENY     ALLOW    FAIL   1.3.1
pay      vault    8080  ALLOW    ALLOW    ok     1.2.5
pay      vault    9090  DENY     ALLOW    FAIL   1.2.5
pay      gateway  8080  DENY     ALLOW    FAIL   1.3.2
pay      shop     8080  DENY     ALLOW    FAIL   1.3.2
vault    pay      8080  DENY     ALLOW    FAIL   1.3.2
matrix: 11 flows, 3 as expected, 8 not
```

The lab then adds a default-deny policy to each namespace, in both
directions, and an allow-dns policy that lets egress reach the cluster DNS
Pods in `kube-system`. That is the pair [02.06][ch02-06] builds in its step 2,
once per namespace, and it explains why egress deny blocks DNS too. Without
allow-dns every probe would fail on the name lookup and report DNS-FAIL, which
tells you nothing about the flow under test.

On top of that, the lab adds six policies for its three allowed hops: shop to
gateway, gateway to pay and pay to vault. A hop needs an egress policy on the
source and an ingress policy on the destination. The one to read in full is
the policy that lets the gateway reach the payment Pod. It admits Pods labelled
`app: gateway` in the `p18-11-conn` namespace, and on port 8080 only. The
matching egress policy, `gateway-to-pay`, is in the script.

```yaml
# netpol.yaml, the ingress half of gateway to pay
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pay-from-gateway
  namespace: p18-11-cde
spec:
  podSelector:
    matchLabels: { app: pay }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-11-conn
          podSelector:
            matchLabels: { app: gateway }
      ports:
        - { port: 8080, protocol: TCP }
```

A single `from` entry that has both a `namespaceSelector` and a `podSelector`
selects Pods with that label in the namespace with that name. Kubernetes reads
the two selectors as one rule, not as two entries that each match more.

With the policies in place, the matrix ran again as step 33g, after the
lab's 20 second wait. All eleven flows matched:

```bash
kubectl apply -f netpol.yaml
sleep 20
matrix matrix.psv
```

<!-- gate: output -->
```text
from     to       port  expected observed result PCI DSS 4.0
shop     gateway  8080  ALLOW    ALLOW    ok     -
shop     pay      8080  DENY     DENY     ok     1.3.1
shop     vault    8080  DENY     DENY     ok     1.3.1
gateway  pay      8080  ALLOW    ALLOW    ok     1.3.1
gateway  pay      9090  DENY     DENY     ok     1.3.1
gateway  vault    8080  DENY     DENY     ok     1.3.1
pay      vault    8080  ALLOW    ALLOW    ok     1.2.5
pay      vault    9090  DENY     DENY     ok     1.2.5
pay      gateway  8080  DENY     DENY     ok     1.3.2
pay      shop     8080  DENY     DENY     ok     1.3.2
vault    pay      8080  DENY     DENY     ok     1.3.2
matrix: 11 flows, 11 as expected, 0 not
```

The matrix needs time after each change. The comments in
[`labs/08-06.sh`](../examples/security-lab/labs/08-06.sh) record that on
kindnet a new Pod's first seconds are not filtered, and
[02.06][ch02-06] covers NetworkPolicy on kind. The lab sleeps 20 s after each
change, and that 20 s is the lab's allowance, not an upstream figure. In the
recording, the Pods were created at 11:47:47 and the first segmented matrix
began at 11:48:11, 24 s later and 20 s after the policies. That is below the
30 s that `08-06.sh` waits before its probe, so the caveat could have applied.
That script's probe is a new Pod, though, and here the sources were Pods
that already existed. Had the caveat applied, a DENY row would have shown a
false ALLOW in step 33g, and none did. The step 33h runs began 70 s or more
after the Pods were created.

A passing matrix is not the penetration test that PCI DSS asks for.
Requirement 11.4.5 covers segmentation. If segmentation is used to isolate the
CDE, penetration tests of the segmentation controls are performed at least
once every 12 months and "after any changes to segmentation controls/methods".
They are performed by a qualified internal resource or a qualified external
third party, and the standard asks for organizational independence of the
tester. Requirement 11.4.6 is the six-month form for service providers. The
matrix is a repeatable check between those tests. It shows that a flow
changed. It does not show that a tester cannot get past the boundary.

The three rows tagged 1.3.2 are all flows between Pods in the cluster, and
the tag is a pointer to the requirement, not a claim of coverage. Outbound
traffic is what an assessor reads 1.3.2 for, and the matrix has no row for
egress from the CDE to an address outside the cluster, to the API server or to
a cloud metadata address. It probes only TCP, through Services. Add those
rows before you call the 1.3.2 column evidence.

#### Drift: one side, then both

A boundary has two sides. For `shop` to reach `pay`, the egress of the
out-of-scope namespace must allow the flow and the ingress of the CDE must
allow it too. The lab tests that with two debug policies, each marked as
insecure, and each opens one side. The ingress half first:

```yaml
# INSECURE ON PURPOSE: a debug change that allows all ingress to the cardholder-data
# namespace. Lab cluster only.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: debug-allow-ingress
  namespace: p18-11-cde
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
  ingress:
    - {}
```

The egress half is the mirror image, in the out-of-scope namespace:

```yaml
# INSECURE ON PURPOSE: the second half of the debug change, all egress from the
# out-of-scope namespace. Lab cluster only.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: debug-allow-egress
  namespace: p18-11-out
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - {}
```

With the ingress half alone, the matrix still passed. The out-of-scope side
still denied the flow, and a flow needs both sides to allow it:

```bash
kubectl apply -f debug-ingress.yaml
sleep 20
matrix matrix.psv
```

<!-- gate: output -->
```text
matrix: 11 flows, 11 as expected, 0 not
```

With both halves, two rows failed. Both are flows from `shop`, the one
out-of-scope Pod, into the cardholder side:

```bash
kubectl apply -f debug-egress.yaml
sleep 20
matrix matrix.psv
```

<!-- gate: output -->
```text
from     to       port  expected observed result PCI DSS 4.0
shop     gateway  8080  ALLOW    ALLOW    ok     -
shop     pay      8080  DENY     ALLOW    FAIL   1.3.1
shop     vault    8080  DENY     ALLOW    FAIL   1.3.1
gateway  pay      8080  ALLOW    ALLOW    ok     1.3.1
gateway  pay      9090  DENY     DENY     ok     1.3.1
gateway  vault    8080  DENY     DENY     ok     1.3.1
pay      vault    8080  ALLOW    ALLOW    ok     1.2.5
pay      vault    9090  DENY     DENY     ok     1.2.5
pay      gateway  8080  DENY     DENY     ok     1.3.2
pay      shop     8080  DENY     DENY     ok     1.3.2
vault    pay      8080  DENY     DENY     ok     1.3.2
matrix: 11 flows, 9 as expected, 2 not
```

After both debug policies were deleted, the matrix passed again:

```bash
kubectl delete -f debug-ingress.yaml -f debug-egress.yaml
sleep 20
matrix matrix.psv
```

<!-- gate: output -->
```text
matrix: 11 flows, 11 as expected, 0 not
```

The lesson is in the middle run. One open half still passes the matrix,
because the flow also needs the other half, and here the other half was
closed: the matrix has one out-of-scope source namespace, and its egress was
default-deny. The matrix tests only the sources it lists. In a real cluster,
a namespace with no egress policy, such as `kube-system`, a team namespace or
a new one, already has its half open. A debug policy that allows all ingress
to the CDE is then a breach at once, and a matrix that names no flow from that
namespace does not notice. So list at least one source from each class of
namespace, including one with no egress policy. The matrix caught the change
here only when the second half was opened. It is worth running after every
network change in CI, not only before an audit. Requirement 11.4.5 asks for
testing "after any changes to segmentation controls/methods", and a change
that opens one side is exactly that change.

#### Nodes for in-scope workloads

Namespaces keep Pods apart by label, but the Pods still share the node's
hardware. [04.02][ch04-02] builds a dedicated pool from a taint, a toleration
and required node affinity, and it says which part the scheduler does not
enforce. This section only adds the scope label to that recipe. The lab puts
a label and a `NoSchedule` taint on the one node. The script sets `NODE` to
the node's name. It then creates two more Pods. `late-shop` is `shop` under
another name. `late-pay` is `pay` under another name, with these two extra
fields in its spec, the toleration that lets it onto the tainted node and the
selector that sends it there:

```yaml
# late-pay.yaml, the lines added to the Pod spec. A fragment, not a manifest.
  nodeSelector:
    scope.example/pci: cde
  tolerations:
    - { key: scope.example/pci, operator: Equal, value: cde, effect: NoSchedule }
```

The two commands that mark the node:

```bash
kubectl label node "$NODE" scope.example/pci=cde
kubectl taint node "$NODE" scope.example/pci=cde:NoSchedule
```

<!-- gate: output -->
```text
node/bookstore-control-plane labeled
# ...
node/bookstore-control-plane tainted
```

After `kubectl apply -f late-shop.yaml -f late-pay.yaml`, the out-of-scope
Pod, which has no toleration, stays Pending. The event gives the reason:

```bash
kubectl get pod late-shop -n p18-11-out --no-headers | awk '{print $1, $2, $3}'
kubectl get pod late-pay -n p18-11-cde --no-headers | awk '{print $1, $2, $3}'
kubectl get events -n p18-11-out --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
```

<!-- gate: output -->
```text
late-shop 0/1 Pending
# ...
late-pay 1/1 Running
# ...
0/1 nodes are available: 1 node(s) had untolerated taint(s). preemption: 0/1 nodes are available: 1 Preemption is not helpful for scheduling.
```

A taint does not move Pods that are already there: "No new Pods will be
scheduled on the tainted node unless they have a matching toleration. Pods
currently running on the node are not evicted" ([taints and
tolerations][k8s-taint]). The toleration lets the in-scope Pod run there but
does not pull it there, so the lab also gives it a `nodeSelector`. When the
lab removed the taint, `late-shop` ran.

Two things here are not enforced, and the lab ran neither. First, any Pod
author can add the same toleration and selector, so "keeps other Pods off"
holds only for Pods that do not ask. Pair the taint with an admission rule
that allows the toleration only in namespaces labelled `cde`
([05.07][ch05-07]). Second, the lab's node label, `scope.example/pci`, is one
a kubelet may set on its own node. A placement label should sit under the
`node-restriction.kubernetes.io/` prefix, so that a compromised kubelet cannot
label itself into the scope ([04.02][ch04-02] tests the prefix).

One node cannot show separation. The check here is that the scheduler keeps a
Pod off the node, which is a mechanism check. It says nothing about whether
two Pods on the same node are isolated from each other. Pods on a shared node
share a kernel, and [05.05][ch05-05] covers what that means.

#### Audit logs and Secrets at rest

These two requirements sit next to the lab. Neither was run in this section.
Requirement 10.2.1 reads "Audit logs are enabled and active for all system
components and cardholder data." Audit logs are covered in [05.08][ch05-08].
Scoping the audit policy means deciding whether the in-scope namespaces get
their own rules and at which level. The policy in 05.08 records Secrets at
`Metadata`, so that the log does not hold the values, and that is worth
keeping in a cardholder-data namespace. Requirement 3.5.1 is about the primary
account number (PAN) being unreadable wherever it is stored. It does not name
Kubernetes Secrets. Secrets that hold credentials sit closer to 8.3.2, which
in the SAQ D reprint reads "Strong cryptography is used to render all
authentication factors unreadable during transmission and storage on all
system components." Encryption of Secrets in etcd, from [05.04][ch05-04], is
something an assessor may read for either. It does not by itself satisfy them.

#### HIPAA technical safeguards, mapped

The technical safeguards of the HIPAA Security Rule are at 45 CFR 164.312
([eCFR][ecfr-312]). The table maps each paragraph to the place in this guide
that covers it. "Required" and "Addressable" are the labels eCFR gives the
implementation specifications, and the table keeps them.

| 45 CFR 164.312 | eCFR label | Where this guide covers it |
| --- | --- | --- |
| (a)(1) access control | - | [05.01][ch05-01], and [02.06][ch02-06] for which workloads may reach which |
| (a)(2)(i) unique user identification | Required | [05.01][ch05-01] |
| (a)(2)(ii) emergency access procedure | Required | not covered |
| (a)(2)(iii) automatic logoff | Addressable | not covered |
| (a)(2)(iv) encryption and decryption | Addressable | [05.04][ch05-04], for etcd encryption of Secrets only |
| (b) audit controls | - | [05.08][ch05-08] |
| (c)(1) integrity | - | Part 4 checksums and [05.03][ch05-03], for the bundle |
| (c)(2) mechanism to authenticate ePHI | Addressable | Part 4 checksums and [05.03][ch05-03] signing, for the bundle |
| (d) person or entity authentication | - | [05.01][ch05-01] |
| (e)(1) transmission security | - | [11.04][ch11-04]: mTLS between two workloads ran; STRICT is cited, not run |
| (e)(2)(i) integrity controls | Addressable | Part 4 checksums and [05.03][ch05-03], for the bundle |
| (e)(2)(ii) encryption | Addressable | [11.04][ch11-04] for mTLS between workloads, and [02.04][ch02-04] for TLS at the ingress |

Two cautions. Rows (a)(1) and (a)(2)(iv) are mapped loosely. A NetworkPolicy
limits which workloads may connect, not which users may sign in, and etcd
encryption protects Secrets, not ePHI in an application's own storage. The
checksums in Part 4 protect the bundle's own files, not a patient record, so
the (c)(2) and (e)(2)(i) rows show a technique, not ePHI integrity. The
(e)(2)(ii) row covers two hops, workload to workload and client to
ingress, and not the whole path of a record. A business associate agreement
and the Privacy and Breach rules are not technical, and this part does not
cover them.

A Security Rule proposed rule was published on 2025-01-06 ([Federal
Register][nprm]). A Federal Register search on 2026-12-21 found no final rule
for it. eCFR's version history for 164.312 has one version, dated
2016-12-30, and the section's own source note ends at 78 FR 5694
(2013-01-25). So the text above is the text in force, and the proposed rule is
not.

### Part 4: the evidence bundle

The earlier parts of this chapter produced scan results, a control map and
policy reports. This part puts them in one bundle, names the bundle by its
digest, signs it, and shows what an auditor does with it later. The commands
and output are from the lab transcript, steps 34 to 43, in
[`evidence/18-11.txt`](../examples/security-lab/evidence/18-11.txt).

[05.10](../05-security/10-capstone-attack-and-harden-the-bookstore.md) ends
its lab with an evidence table, and that table has a Where column that names
the transcript steps. The bundle follows the same pattern:

| Evidence | What it shows | Where |
|---|---|---|
| Scan state by digest | The digest the node ran, and its vulnerability counts | Step 34 |
| Control map | Twelve rows, with SOC 2 and SSDF columns and the evidence for each | Step 35 |
| Bundle index and checksums | The 15 files, the index by control ID, 14 checksums that match | Steps 36 and 41 |
| Signature and attestation | A sign/v1 bundle and an attestation for the index, on the digest | Steps 38 and 39 |
| Retention | The retain-until date on the bundle, and a fixture past its date | Steps 37 and 40 |
| Auditor's read | The image that ran, its scan state, and the failing rows | Steps 41 and 42 |
| Tamper check | A one-byte change, caught by the checksums | Step 43 |

#### Scan state by digest

The control map and the bundle both need to say which image ran. A tag can
move to a new image, so the lab does not scan the tag. It reads the digest
from the running Pod and scans that. The `imageID` field in the Pod status
holds it.

```bash
kubectl -n p18-11-app get pod ok -o jsonpath='{.status.containerStatuses[0].imageID}{"\n"}'
```

<!-- gate: output -->
```
docker.io/curlimages/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
```

The lab keeps the part after the `@` and checks it:

```bash
IMG_ID=$(kubectl -n p18-11-app get pod ok -o jsonpath='{.status.containerStatuses[0].imageID}')
IMG_DIGEST=${IMG_ID#*@}
echo "digest: $IMG_DIGEST"
```

<!-- gate: output -->
```
digest: sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777
```

Next, Trivy scans that digest. The scan runs against the remote image, with
the vulnerability scanner only:

```bash
trivy image --quiet --scanners vuln --skip-java-db-update --image-src remote --format json --output trivy-image.json "docker.io/curlimages/curl@$IMG_DIGEST"
```

The `jq` filter counts findings by severity:

```bash
jq -r '[.Results[]?.Vulnerabilities[]?.Severity]|group_by(.)|map("\(.[0])=\(length)")|join(" ")' trivy-image.json
```

<!-- gate: output -->
```
CRITICAL=1 HIGH=43 LOW=10 MEDIUM=29
```

`group_by` sorts the severity names alphabetically, so LOW prints before
MEDIUM. The four counts add to 83, the same figure the control map shows for
the scan row.

A scan result is only as current as the database it was checked against. The
bundle records the database version and when it was last updated:

```bash
trivy version --format json | jq -r '.VulnerabilityDB|"vulnerability database version \(.Version), updated \(.UpdatedAt)"'
```

<!-- gate: output -->
```
vulnerability database version 2, updated 2026-12-10T19:09:16.908625157Z
```

Without that line, a clean scan is a claim about an unknown date. With it,
the auditor can ask whether the database was fresh when the scan ran.

#### The control map with SOC 2 and SSDF columns

[05.09](../05-security/09-running-security-on-a-platform-team.md) says that
nothing in its pipeline links a gate result to a control number. The map below
is what links them here: each of its rows names a CIS ID, a source and a
status taken from a result this run produced. It is a new 12-row map for the
lab's checks. It does not extend 05.09's own CIS table.

The map ties each control the lab checks to two outside references. The first
is the AICPA's
[2017 Trust Services Criteria, with the 2022 revised points of focus][tsc].
The map uses six of its criteria: CC6.1, CC6.6, CC6.8, CC7.1, CC7.2 and CC8.1.
The 2022 revision changed the points of focus, not the criteria.

The second is NIST's
[SP 800-218, the Secure Software Development Framework][ssdf],
version 1.1. The map uses five of its practices: PW.9, PW.4, PS.2, RV.1 and
PW.7. SSDF 1.2 is an initial public draft, released 2025-12-17. You can read
it at [its draft page](https://csrc.nist.gov/pubs/sp/800/218/r1/ipd). This
map uses 1.1 because that is the final version.

For US federal work, OMB memorandum [M-26-05][x9] (2026-01-23) reads: "OMB
Memoranda M-22-18 and M-23-16, a companion policy, are hereby rescinded."
Agencies "may choose to use" the Secure Software Development Attestation Form,
and "may also choose to adopt contractual terms that require a software
producer to provide a current software bill of materials (SBOM) upon request."
The memo therefore removes those two memos as the basis for requiring the
form. It does not change the SSDF text, and it does not say what a customer or
an auditor may ask of you. CISA's page for the form says it is based on SSDF
1.1 and still cites M-26-05. This is a reading of the quoted text and not
legal advice.

The criteria and practices say the following. The SOC 2 text is quoted from a
hosted copy of the AICPA's TSP Section 100, March 2020 update ([criteria
text][x10]), so check it against the AICPA download before you rely on it.
Each criterion is a sentence about what "the entity" does, and the table
quotes the rest of it.

| SOC 2 | The criterion, abridged |
|---|---|
| CC6.1 | "implements logical access security software, infrastructure, and architectures over protected information assets to protect them from security events to meet the entity's objectives" |
| CC6.6 | "implements logical access security measures to protect against threats from sources outside its system boundaries" |
| CC6.8 | "implements controls to prevent or detect and act upon the introduction of unauthorized or malicious software" |
| CC7.1 | "uses detection and monitoring procedures to identify (1) changes to configurations that result in the introduction of new vulnerabilities, and (2) susceptibilities to newly discovered vulnerabilities" |
| CC7.2 | "monitors system components and the operation of those components for anomalies that are indicative of malicious acts, natural disasters, and errors" |
| CC8.1 | "authorizes, designs, develops or acquires, configures, documents, tests, approves, and implements changes to infrastructure, data, software, and procedures to meet its objectives" |

The SSDF practices are named in NIST's [SSDF 1.1 text][x11]:

| SSDF | The practice |
|---|---|
| PW.9 | Configure Software to Have Secure Settings by Default |
| PW.4 | Reuse Existing, Well-Secured Software When Feasible Instead of Duplicating Functionality |
| PS.2 | Provide a Mechanism for Verifying Software Release Integrity |
| RV.1 | Identify and Confirm Vulnerabilities on an Ongoing Basis |
| PW.7 | Review and/or Analyze Human-Readable Code to Identify Vulnerabilities and Verify Compliance with Security Requirements |

The mapping is the author's judgement. No auditor or NIST document assigns
these controls to these criteria. Check each row with your own auditor.

Each row has seven fields: the CIS control, the topic, the SOC 2 criterion,
the SSDF practice, the tool that produced the evidence, its status, and the
evidence file. A dash means there is none. The transcript prints the rows
without a header line, so read the columns in that order:

```bash
column -t -s "$(printf '\t')" control-evidence.tsv | cut -c1-150
```

<!-- gate: output -->
```
1.1.1   API server manifest permissions                   CC6.1  -     kube-bench   PASS                   kube-bench-cis-1.12.json
1.2.16  API server audit log path                         CC7.2  -     kube-bench   FAIL                   kube-bench-cis-1.12.json
4.1.1   kubelet service file permissions                  CC6.1  -     kube-bench   FAIL                   kube-bench-cis-1.12.json
5.1.6   service account tokens mounted only where needed  CC6.1  PW.9  kubescape    failed                 kubescape-cis-1.12-nsa.json
5.2.2   privileged containers                             CC6.1  PW.9  kyverno      pass                   policy-evidence.json
5.2.2   privileged containers, second tool                CC6.1  PW.9  prowler      FAIL                   prowler-cis-1.12.csv
5.2.7   root containers                                   CC6.1  PW.9  kyverno      pass                   policy-evidence.json
5.3.2   every namespace has a NetworkPolicy               CC6.6  PW.9  kubescape    failed                 kubescape-cis-1.12-nsa.json
-       third-party images from an approved registry      CC6.8  PW.4  kyverno      fail                   policy-evidence.json
-       images pinned by digest                           CC8.1  PS.2  kyverno      pass                   policy-evidence.json
-       image vulnerability scan state                    CC7.1  RV.1  trivy-image  83 findings            trivy-image.json
-       change approved before merge                      CC8.1  PW.7  manual       no evidence collected  -
```

Two rows read the same control, 5.2.2, and the two tools disagree. Kyverno
passes it and Prowler fails it. The map keeps both rows and does not pick a
winner. The tools look at different things: the Kyverno policy matches Pods in
`p18-11-app` only, and it passed the two Pods there, while Prowler reads the
whole cluster. Kubescape, Trivy and the operator found a privileged container
elsewhere in it, in the `kube-proxy` DaemonSet, though the transcript does not
show which object Prowler's FAIL names. A `pass` row is only as wide as the
policy that wrote it.

The last row is the deliberate gap. The lab collected no evidence that a
change was approved before merge. The row says so, and the lab counts it:

```bash
echo "rows with no evidence: $(awk -F'\t' '$6=="no evidence collected"' control-evidence.tsv | wc -l | tr -d ' ')"
```

<!-- gate: output -->
```
rows with no evidence: 1
```

The bundle is a folder of files: the scan outputs, the policy reports, the
control map, the images that were running and an index. The index lists the
control rows with their CIS ID, SOC 2 criterion, SSDF practice, status and
file, so the auditor can start from a criterion and reach the evidence. The
lab builds it from the map with `jq`, and `SHA256SUMS` from `sha256sum`. First,
the file count:

```bash
ls bundle | wc -l | xargs echo "files in the bundle:"
```

<!-- gate: output -->
```
files in the bundle: 15
```

The bundle holds 15 files. `SHA256SUMS` checks 14 of them. The checksum list
cannot list its own hash, so the 15th is the list itself.

The index header names the controls, the cluster and the Kubernetes version:

```bash
jq -r '"index: \(.controls|length) controls, cluster \(.cluster), kubernetes \(.kubernetes)"' bundle/index.json
```

<!-- gate: output -->
```
index: 12 controls, cluster kind-bookstore, kubernetes v1.37.0
```

A criterion lookup reads each row's CIS ID, status and source. This one is
for CC6.1:

```bash
jq -r '.controls[]|select(.soc2=="CC6.1")|"\(.cis) \(.status) \(.source)"' bundle/index.json
```

<!-- gate: output -->
```
1.1.1 PASS kube-bench
4.1.1 FAIL kube-bench
5.1.6 failed kubescape
5.2.2 pass kyverno
5.2.2 FAIL prowler
5.2.7 pass kyverno
```

Then the checksums. Each line of `SHA256SUMS` is compared with its file, and
the lab counts the lines that say OK:

```bash
(cd bundle && sha256sum -c SHA256SUMS | grep -c ': OK$' | xargs echo "files whose checksum matches:")
```

<!-- gate: output -->
```
files whose checksum matches: 14
```

#### Push, sign, retain

The bundle goes to a local registry, `registry:3`, which the lab starts as a
container named `p18-11-registry`, bound to `127.0.0.1:5000`. The lab pins the
image by digest, as [05.03](../05-security/03-supply-chain.md) and its lab
script do:

```text
registry:3@sha256:d4032d4cc323c1731c707931ecada07a53076eac38e3b61ae57533f170f2c6c3
```

A bundle is an OCI artifact here. The lab packs the folder into
`evidence.tar.gz`, and the push gives the artifact a type and two annotations:
the retention date and the cluster name. The lab computes the retention date
as 2555 days from the run date.

```bash
oras push --plain-http localhost:5000/evidence/bookstore:$(date -u +%Y-%m-%d) \
  --artifact-type application/vnd.example.evidence.bundle.v1+json \
  --annotation "security.example/retain-until=2033-12-09" \
  --annotation "security.example/cluster=kind-bookstore" \
  evidence.tar.gz:application/gzip 2>&1 | grep -E 'Pushed|Digest'
```

<!-- gate: output -->
```
Pushed [registry] localhost:5000/evidence/bookstore:2026-12-11
Digest: sha256:a9e7f90547f71cf7354cfe641473f10b390e8e7b550b0f855ae0f8792f3463b3
```

The tag is only a label. The digest is what the lab records, because a
registry tag can be moved and a digest cannot. The lab reads the digest from
the tag with `oras manifest fetch --descriptor` and keeps it in `$D`, and
`$REG` is `localhost:5000`:

```bash
D=$(oras manifest fetch --plain-http --descriptor "$REG/evidence/bookstore:$(date -u +%Y-%m-%d)" 2>/dev/null | jq -r .digest)
```

```bash
echo "bundle digest recorded: ${D:0:19}..."
```

<!-- gate: output -->
```
bundle digest recorded: sha256:a9e7f90547f7...
```

The manifest carries the annotations. Fetching it by digest shows them:

```bash
oras manifest fetch --plain-http "$REG/evidence/bookstore@$D" | jq -c '{artifactType, annotations, layers:[.layers[]|{mediaType,size}]}'
```

<!-- gate: output -->
```
{"artifactType":"application/vnd.example.evidence.bundle.v1+json","annotations":{"org.opencontainers.image.created":"2026-12-11T00:42:14Z","security.example/cluster":"kind-bookstore","security.example/retain-until":"2033-12-09"},"layers":[{"mediaType":"application/gzip","size":217578}]}
```

The `security.example/retain-until` annotation is the date the bundle must be
kept until. The value in the lab, 2033-12-09, is seven years on (2555 days).
That is an example chosen for this run, not a standard. The compliance owner
chooses the real period.
[14.05](../14-eks-in-production-a-to-z/05-logging-and-metrics-cost.md) says to
"choose the retention with your compliance owner, and write it down", and
[14.14](../14-eks-in-production-a-to-z/14-backup-and-restore-velero.md) says to
plan retention against the compliance regime.

Signing comes next. The lab generates a key pair with an empty password. It is
a throwaway key for the lab, and a real signing key does not belong in a
lab folder.

```bash
COSIGN_PASSWORD= cosign generate-key-pair
```

<!-- gate: output -->
```
Private key written to cosign.key
Public key written to cosign.pub
```

The digest is signed with the private key. The lab passes a signing config
that lists no certificate authority, no OIDC provider, no transparency log and
no timestamp authority, so nothing is sent to a public log. This is the recipe
of [05.03](../05-security/03-supply-chain.md), which runs the same cosign
v3.1.4.

```bash
COSIGN_PASSWORD= cosign sign --yes --key cosign.key --signing-config=signing-config.json "$REG/evidence/bookstore@$D" 2>&1 | tail -2
```

<!-- gate: output -->
```
Signing artifact...
Pushing signature to: localhost:5000/evidence/bookstore
```

The index is then attested. An attestation is a signed statement about the
digest, here with the index file as its payload and a custom predicate type:

```bash
COSIGN_PASSWORD= cosign attest --yes --key cosign.key --signing-config=signing-config.json --type https://security.example/evidence-index/v1 --predicate bundle/index.json "$REG/evidence/bookstore@$D" 2>&1 | tail -2
```

<!-- gate: output -->
```
Using payload from: bundle/index.json
Signing artifact...
```

Because the signing config lists no transparency log, the signature is in no
log. The verify commands in the next section therefore pass
`--insecure-ignore-tlog`, which skips the log check. The sign and attest
commands above do not need the flag.

This is not keyless signing. Keyless signing binds the signature to an
identity from an OIDC provider, through Sigstore. This run binds it to the
public key in `cosign.pub` and nothing else. Anyone with the private key can
sign the same digest, so the signature proves possession of the key, not who
made the bundle.

Everything attached to the digest can be listed:

```bash
oras discover --plain-http "$REG/evidence/bookstore@$D" | sed 's/sha256:\([0-9a-f]\{12\}\)[0-9a-f]*/sha256:\1.../g'
```

<!-- gate: output -->
```
localhost:5000/evidence/bookstore@sha256:a9e7f90547f7...
└── application/vnd.dev.sigstore.bundle.v0.3+json
    ├── sha256:548117b5d760...
    │   └── [annotations]
    │       ├── org.opencontainers.image.created: "2026-12-11T00:42:15Z"
    │       ├── dev.sigstore.bundle.content: dsse-envelope
    │       └── dev.sigstore.bundle.predicateType: https://sigstore.dev/cosign/sign/v1
    └── sha256:f2d08be7bd34...
        └── [annotations]
            ├── dev.sigstore.bundle.content: dsse-envelope
            ├── dev.sigstore.bundle.predicateType: https://security.example/evidence-index/v1
            └── org.opencontainers.image.created: "2026-12-11T00:42:15Z"
```

Two referrers hang off the digest, both of type
`application/vnd.dev.sigstore.bundle.v0.3+json`. One carries the
`sigstore.dev/cosign/sign/v1` predicate, which is the signature. The other
carries the custom predicate, which is the attestation of the index. The
`sed` in the command shortens the digests to twelve characters for the page.

Retention has to be checked too. The lab pushes an earlier bundle, a fixture
dated in the past, with a retain-until date that has already passed:

```bash
oras push --plain-http localhost:5000/evidence/bookstore:2019-01-01 --artifact-type application/vnd.example.evidence.bundle.v1+json --annotation "security.example/retain-until=2019-02-01" evidence.tar.gz:application/gzip 2>&1 | grep Pushed
```

<!-- gate: output -->
```
Pushed [registry] localhost:5000/evidence/bookstore:2019-01-01
```

Then the sweep reads the retain-until annotation on each tag and reports
its state. It is a shell function in the lab script. It lists the tags in the
repository, skips any tag that starts with `sha256-`, fetches each
manifest by digest, and compares the annotation with today's date:

```bash
sweep() {
  local tag desc d ru st
  printf '%-12s %-20s %-12s %s\n' tag digest retain-until state
  for tag in $(oras repo tags --plain-http "$REG/evidence/bookstore" | grep -v '^sha256-' | sort); do
    desc=$(oras manifest fetch --plain-http --descriptor "$REG/evidence/bookstore:$tag")
    d=$(echo "$desc" | jq -r .digest)
    ru=$(oras manifest fetch --plain-http "$REG/evidence/bookstore@$d" | jq -r '.annotations["security.example/retain-until"]')
    st=hold; [[ "$ru" < "$(date -u +%F)" ]] && st="past retention, candidate for removal"
    printf '%-12s %-20s %-12s %s\n' "$tag" "${d:0:19}..." "$ru" "$st"
  done
}
```

```bash
sweep
```

The sweep only reports. The transcript shows the 2019 bundle as a candidate
for removal, and it does not show a delete:

<!-- gate: output -->
```
tag          digest               retain-until state
2019-01-01   sha256:2cdd9563d2f3... 2019-02-01   past retention, candidate for removal
2026-12-11   sha256:a9e7f90547f7... 2033-12-09   hold
```

A bundle past its date is a candidate, not a deletion. Someone with the
authority to remove it should decide, and the decision goes in the record.

#### The auditor's side

Later, an auditor asks for the bundle. The auditor pulls it by digest, not by
tag, and the first step is the pull itself:

```bash
oras pull --plain-http -o audit "$REG/evidence/bookstore@$D" | tail -1
```

<!-- gate: output -->
```
Digest: sha256:a9e7f90547f71cf7354cfe641473f10b390e8e7b550b0f855ae0f8792f3463b3
```

The auditor then verifies the signature against the public key. The exit
code is the answer, and the verify output goes to a file:

```bash
cosign verify --key cosign.pub --insecure-ignore-tlog "$REG/evidence/bookstore@$D" >verify.json 2>verify.err; echo "cosign verify exit=$?"
```

<!-- gate: output -->
```
cosign verify exit=0
```

The verify output names the digest that was signed:

```bash
jq -r '.[0].critical.image."docker-manifest-digest"|.[0:19]' verify.json
```

<!-- gate: output -->
```
sha256:a9e7f90547f7
```

The attestation is checked the same way, for its predicate type:

```bash
cosign verify-attestation --key cosign.pub --insecure-ignore-tlog --type https://security.example/evidence-index/v1 "$REG/evidence/bookstore@$D" 2>/dev/null | jq -r '.payload' | base64 --decode | jq -r '.predicateType'
```

<!-- gate: output -->
```
https://security.example/evidence-index/v1
```

The bundle is unpacked, and the checksums are checked again:

```bash
mkdir -p audit/unpacked && tar -xzf audit/evidence.tar.gz -C audit/unpacked
(cd audit/unpacked && sha256sum -c SHA256SUMS | grep -c ': OK$' | xargs echo "files whose checksum matches:")
```

<!-- gate: output -->
```
files whose checksum matches: 14
```

Now the auditor reads the content. The first question is which image ran.
The auditor reads the image and imageID for each Pod in the lab namespace:

```bash
jq -r '.[]|select(.namespace=="p18-11-app")|"\(.namespace) \(.image|split("@")[0]) \(.imageID|split("@")[1]|.[0:19])..."' audit/unpacked/images-running.json | sort -u
```

<!-- gate: output -->
```
p18-11-app sha256:370bbf807caa020e727500e6b766909ea247ea1b93d2823d0ebb142af498af79 sha256:58adaa4e8dca...
p18-11-app sha256:cd073f4c5f6a8e9dc6f3125ba00cf60819cae95c1ec84a1f146ee4a9cf9e803f sha256:278fb9dbcca9...
```

The lab built `images-running.json` from the `image` and `imageID` fields in
every Pod's status. The second column is the `image` field, which on this
runtime holds a bare `sha256:` value and not a registry name. The third is the
`imageID` digest the node ran, cut short. The `58adaa4e8dca...` digest is the
one step 34 read from the running Pod, and `278fb9dbcca9...` is the pause
image of the `offlist` Pod. The auditor gets the scan state for the same
digests from the bundle:

```bash
jq -r '[.Results[]?.Vulnerabilities[]?.Severity]|group_by(.)|map("\(.[0])=\(length)")|join(" ")|if .=="" then "no findings" else . end' audit/unpacked/trivy-image.json
```

<!-- gate: output -->
```
CRITICAL=1 HIGH=43 LOW=10 MEDIUM=29
```

The index also says when the bundle was generated and how fresh the
vulnerability database was:

```bash
jq -r '"bundle generated \(.generated), vulnerability database updated \(.trivyDbUpdated)"' audit/unpacked/index.json
```

<!-- gate: output -->
```
bundle generated 2026-12-11T00:42:09Z, vulnerability database updated 2026-12-10T19:09:16.908625157Z
```

Next, the gap. The auditor lists the rows with no evidence:

```bash
jq -r '.controls[]|select(.status=="no evidence collected")|"gap: \(.topic) (SOC 2 \(.soc2), SSDF \(.ssdf))"' audit/unpacked/index.json
```

<!-- gate: output -->
```
gap: change approved before merge (SOC 2 CC8.1, SSDF PW.7)
```

Then the failing rows, grouped by SOC 2 criterion:

```bash
jq -r '[.controls[]|select(.status|test("fail";"i"))]|group_by(.soc2)|.[]|"SOC 2 \(.[0].soc2): failing \(length), CIS ids \([.[].cis]|join(" "))"' audit/unpacked/index.json
```

<!-- gate: output -->
```
SOC 2 CC6.1: failing 3, CIS ids 4.1.1 5.1.6 5.2.2
SOC 2 CC6.6: failing 1, CIS ids 5.3.2
SOC 2 CC6.8: failing 1, CIS ids -
SOC 2 CC7.2: failing 1, CIS ids 1.2.16
```

So, per criterion:

- CC6.1 has three failing rows: 4.1.1 (kube-bench), 5.1.6 (Kubescape) and
  5.2.2 (Prowler). The Kyverno rows for 5.2.2 and 5.2.7 pass.
- CC6.6 has one: 5.3.2, a namespace with no NetworkPolicy.
- CC6.8 has one, the third-party registry row. It has no CIS ID.
- CC7.2 has one: 1.2.16, the API server audit log path.

The gap row for CC8.1 is not in the failing count. It is missing evidence, not
failing evidence, so the auditor reads it separately.

The auditor does not re-scan the cluster. The bundle records what the lab saw
on one date, not a live reading.

#### Tamper

The last step changes one file in the pulled bundle, on purpose, and checks
the checksums. This is a deliberate action, so the failure below is expected.
The command appends one space to the kube-bench result:

```bash
printf ' ' >> audit/unpacked/kube-bench-cis-1.12.json
```

The checksums are then checked, with only the failures shown:

```bash
(cd audit/unpacked && sha256sum -c SHA256SUMS 2>&1 | grep -v ': OK$')
```

<!-- gate: output -->
```
./kube-bench-cis-1.12.json: FAILED
sha256sum: WARNING: 1 computed checksum did NOT match
```

One byte is enough. `grep -v` hides the OK lines, so only the changed file
shows, marked FAILED. The auditor now knows which file to question.

A matching checksum proves a file is unchanged since `SHA256SUMS` was written.
It does not prove the file's content is true. Whoever can rewrite a file can
also rewrite `SHA256SUMS` to match. The checksum list catches accidents and
careless edits. The signature ties the bundle to a key, and the attestation
ties the index to the digest. Neither shows that the scan results are right.
For that, the auditor checks which tools ran, against which database and which
digest, as steps 34 and 42 record them.

[tsc]: https://www.aicpa-cima.com/resources/download/2017-trust-services-criteria-with-revised-points-of-focus-2022
[ssdf]: https://csrc.nist.gov/pubs/sp/800/218/final

## Cited, not run

The lab runs kube-bench, Kubescape, Trivy, Kyverno and Prowler on kind. The
items here are real, but the lab does not run them. Each one says what it
needs and where it is cited.

- **OpenSCAP and node OS profiles.** `oscap xccdf eval --profile P
  --results-arf arf.xml --report report.html CONTENT.xml` scans a system
  against a SCAP profile ([OpenSCAP getting started][open-scap]). The SCAP
  Security Guide content lives in `/usr/share/xml/scap/ssg/content/`. It needs
  a host where `oscap` runs as root, with the content installed. The
  [OpenSCAP manual][oscap-manual] adds that `oscap-podman` scans containers and
  images on Fedora and RHEL 8 or newer. The caveat is immutable systems. A
  Bash fix from `oscap xccdf generate fix` edits files on the node. Talos
  lists an "Immutable file system" and is "managed by a single, declarative
  gRPC API" ([Talos docs][talos]), so on such a node the change goes through
  the API, and a node-OS profile there needs its own plan.
- **Kubescape host scan and the Trivy node collector.** These are the two
  ways the lab's API readers could have judged the node file checks, and the
  lab left both off, so those checks stayed skipped or unevaluated.
  The v4.0.21 help text (`kubescape scan --help`) lists a `--host-scan` flag
  that auto-detects node-agent CRDs, and the [scanning docs][kubescape-scan]
  point to the Kubescape Operator for host data. Trivy runs a node-collector
  job on each node unless `--disable-node-collector` is set, and marks it
  experimental ([Trivy Kubernetes target][trivy-k8s]). Running either would
  show what the scanners report for the node files. This chapter does not.
- **The scheduled gate run.** The lab ran the kube-bench gate once, on demand.
  A `schedule` trigger uses five-field cron in UTC. The shortest interval is
  once every 5 minutes, runs can be delayed under load, and scheduled
  workflows run only on the default branch. In a public repository they are
  disabled after 60 days with no activity ([events that trigger
  workflows][gha-events]). GitHub keeps logs and artifacts for 90 days by
  default, so copy the evidence out of Actions if it must last longer
  ([workflow artifacts][gha-artifacts]).
- **kube-bench as an in-cluster Job.** The lab runs kube-bench on the kind node
  with `docker cp` and `docker exec` instead. The upstream
  [running guide][kb-running] covers the Job form. A container needs the host
  PID namespace and host mounts, and a Job needs host PID, so the Job runs in a
  namespace below `restricted` and belongs on a lab cluster only.
  [05.06][ch05-06] covers the lab's own kube-bench run.
- **Extending 05.09's CIS table.** This chapter builds its own 12-row map with
  SOC 2 and SSDF columns. It did not add those columns to the CIS table in
  [05.09](../05-security/09-running-security-on-a-platform-team.md), and that
  chapter's sentence that nothing links a gate result to a control number is
  still as written there.
- **CIS Controls v8.1.** The lab runs none of them, because they are not
  scanner checks. CIS Controls v8.1 lists 18 Controls and 153 Safeguards in
  three Implementation Groups: IG1, which CIS calls "essential cyber
  hygiene", then IG2 and IG3 ([Controls list][cis-controls] and
  [Implementation Groups][cis-ig]). A Control is a security goal, such as
  Control 4, Secure Configuration of Enterprise Assets and Software. A
  Benchmark is a configuration guide for one product. Controls are not
  Benchmarks, so a clean kube-bench run does not show that a Control is met.
  The CIS site lists the Kubernetes Benchmark at version 2.1.0 on 2026-12-11
  and does not list 1.12, the profile the lab uses. Archived versions sit in
  Workbench ([Kubernetes Benchmark page][cis-k8s]).
- **A formal SOC 2 or SSDF attestation.** An attestation is issued by an
  auditor or by the producer, not by a scanner. This chapter only maps tool
  output to criteria and practices, and the mapping is the author's judgement.
  SOC 2 criteria come from the AICPA's [2017 Trust Services Criteria with 2022
  points of focus][aicpa]. SSDF is NIST SP 800-218. Version 1.1 is
  [final][nist-218], dated 2022-02-03. Version 1.2 was an
  [initial public draft][nist-218-r1] released 2025-12-17, and no final was
  found on 2026-12-11. CISA's [attestation form][cisa-form] is based on SSDF
  1.1 and was revised 2024-05-14. A tool run here can supply evidence for an
  attestation. It cannot be one.
- **PCI DSS assessment.** The assessment itself, the penetration test that
  requirement 11.4.5 asks for, and the yearly scope confirmation in 12.5.2 are
  the organisation's work, with its assessor. Requirement 11.4.6 is the
  six-month form for service providers. None of these was run here. The
  standard's own PDF sits behind a click-through, so the wording Part 3a
  quotes comes from the Council's [SAQ D v4.0][saq-d] reprint.
- **The Council's container guidance.** The Council announced an information
  supplement, "Guidance for Containers and Container Orchestration Tools", on
  2022-09-09, and says it does not supersede or replace any PCI requirement
  ([announcement][pci-containers]). The announcement links the
  [PDF][pci-containers-pdf], which answered HTTP 403 to a script, as the
  standard's PDF does. So it was not read, and no claim in this chapter comes
  from it.
- **HIPAA programme work.** Business associate agreements and the Security
  Rule's [proposed rule][nprm] are programme and policy work. A Federal
  Register search on 2026-12-21 found no final rule. HHS's regulatory agenda
  page returned HTTP 403, so this chapter gives no date for one.
- **FedRAMP, DISA STIGs and GovCloud, as reading.** The Kubernetes STIG V2R6
  was released 2026-04-01, according to a DISA-derived [mirror][stig], with 92
  rules, 18 of them High. The DISA site itself was not reached. AWS publishes
  FIPS endpoints in GovCloud (US) regions that use AWS-LC, such as
  `dynamodb-fips.us-gov-west-1.amazonaws.com` ([AWS FIPS][aws-fips]). On
  the FedRAMP side, the Consolidated Rules for 2026 page on [cryptographic
  module use][fedramp-crypto], read on 2026-12-22, says providers "MUST
  document the cryptographic modules used in each service" where they protect
  federal customer data. It also says providers "SHOULD use cryptographic
  modules or update streams of cryptographic modules with active
  validations" under the NIST Cryptographic Module Validation Program. The
  page lists 2027-01-01 for obtaining and maintaining certification and
  2027-06-01 as the end of a grace period. That is the one FedRAMP source read.
  The authorization boundary and approved or hardened base images are the
  other items that reading usually lists. No FedRAMP source was read for
  either, so the chapter states no boundary rule and no image requirement. The
  guide's own image controls are in [05.03][ch05-03] and [05.07][ch05-07].
  None of this was run.
- **What the scoping lab does not show.** It probes 11 Pod-to-Pod flows over
  HTTP, on one node. It does not test layer 7 rules, a service mesh's own
  policies, traffic from a node to a Pod, host networking, or separation
  between nodes. No row tests egress from the CDE to an address outside the
  cluster, to the API server or to a cloud metadata endpoint, and only TCP is
  probed, through Services and not by Pod IP. The three rows tagged 1.3.2 are
  Pod-to-Pod flows inside the cluster. Add the outbound rows before you call
  the 1.3.2 column evidence. The scope policy matches Pods only, so a Deployment's
  refusal on its ReplicaSet was not run either. Nor were an unlabelled
  namespace, a label edit on a namespace, an admission rule that limits who
  may add the node toleration, or the `node-restriction.kubernetes.io/` label
  prefix for placement.
- **Keyless signing with a transparency log.** The lab signs with a key pair
  it generated and passes `--insecure-ignore-tlog` on verify. Keyless signing
  ties the signature to an identity that the build proves, not to a key file,
  and records it in a transparency log. It needs an identity the build can use
  and a log that the verifier trusts. [05.03][ch05-03] shows the recipe the
  lab follows, and the lab pins cosign [v3.1.4][cosign-314].

The account baseline is in [14.17][ch14-17], which also says that a framework
overlay, SOC 2's evidence collection included, is the organisation's own work.
The 90-day runbook is in [15.12][ch15-12]. Part 3a covers technical scoping
only, and the programme stays the organisation's.

## How it works under the hood

### kube-bench: files, flags and the exit code

`--benchmark cis-1.12` selects the profile. `--config-dir` (`-D`) points at the
profile directories, which the release ships under `cfg`. Each check reads a
file or a flag from the component it covers. A scan sees only what its host and
mounts show, which is why a node run needs root and the node's own files. A
check that cannot see its file says nothing about that file.

The exit code counts FAIL only. `--exit-code` sets the code returned when
checks fail. Tested on the release binary, `--exit-code 7` returned 7 when any
check was FAIL, and 0 when the selected check was only WARN [kb-release].

The lab's run on the kind node gave 68 pass, 12 fail and 51 warn. The 12 FAILs
are what the gate must catch. The 51 warnings do not change the exit code. Each
check's `status` sits under `.Controls[].tests[].results[]` in the JSON, so the
gate reads that status and not the exit code alone.

### Kubescape: scores and skipped controls

The statuses the lab reads from a framework scan are passed, failed and
skipped. A skipped control is one the scan could not evaluate from where it
ran. CIS node file checks such as 1.1.1 need a host scan, so a scan without one
skips them.

`--compliance-threshold` sets the percent below which the command fails and
returns exit code 1, in the words of the v4.0.21 help text. The
[scanning docs][kubescape-scan] show it with `scan framework`, `scan control`
and the resource and control views. The lab ran it only with `scan framework`.

The lab's combined NSA and CIS run gave 63 failed, 38 passed and 55 skipped. A
skipped control is not a pass. Do not add the skipped count to the passed
count, and do not read the score as coverage of what was skipped.

### The operator builds summaryReport from config audit

A ClusterComplianceReport is cluster-scoped, and it "represents the latest
compliance control check results". Its only scanner is config audit, and it
maps control IDs to scanner check IDs [ccr]. The operator reads its
config-audit results, maps them to the controls, and writes the status. With
`reportType: summary` the result sits under `status.summaryReport.controlCheck`,
with `id`, `name`, `severity` and `totalFail` for each control. With `all` it
sits under `status.detailReport`.

Two consequences follow. The CRD page says a "(Manual)" control has no checks
and a default status of FAIL, while the summary in the lab showed
`totalFail=null` for those controls, so check which field your version fills.
A control whose checks never ran can read `totalFail` of 0. The lab's CIS
report shows 0 for node file checks 1.1.1 and 4.1.1, which nobody ran, while
kube-bench FAILs 4.1.1. Zero there means no check ran. It does not mean the
node passed.

### The reports controller aggregates EphemeralReports

Each policy result first lands as an EphemeralReport in `reports.kyverno.io/v1`.
The reports controller aggregates those into a PolicyReport for a namespaced
resource, or a ClusterPolicyReport for a cluster-scoped one, in the
`wgpolicyk8s.io/v1alpha2` API [kyverno-reports]. Results are pass, skip, fail,
warn or error. A rule reports `warn` when `policies.kyverno.io/scored` is
"false", so an unscored policy shows in the report without failing it.

Background scans run per policy and carry no admission request user
information, so they cannot say who made the change they found. The 3.9.2
results carry `policy`, `rule`, `result` and `severity`, but not control IDs.
The lab joins each result to its controls through the policy name and an
annotation on the ClusterPolicy.

### Why a digest is the retention key

A tag is a name that can be moved. A digest is the hash of the content. The lab
pushes the evidence bundle under a dated tag so people can read it, then
records and checks the digest. Its verify and attest steps run against
`evidence/bookstore@` plus that digest. Its image scan runs against
`curlimages/curl@` plus the digest read from the running Pod, not a tag.

Key the evidence by digest for the retention period the organisation chose.
The lab's 2555 days is an example value, not a standard. Evidence keyed only by
tag can be overwritten with no trace, and that is the failure a retention
record exists to prevent.

## Production notes

> **In production:** the accepted-failures list needs one owner, and each
> entry needs an expiry that a machine enforces. The lab counts the entries in
> `accepted.txt` with `grep -vc '^#'`. Name who signs each entry, and set a
> review date before its expiry. A lapsed entry should return its finding to
> the queue by itself.

> **In production:** keep evidence in a real registry, not `registry:3` on
> `localhost:5000` over `--plain-http`, which is a test setup. Put the bundle
> and its signatures in write-once storage, such as an object-locked bucket,
> and serve the registry over TLS.

> **In production:** sign with keyless signing, or keep the key in a KMS or HSM
> that the pipeline can use but not read. The lab generates its key with an
> empty `COSIGN_PASSWORD`, which is for a lab only. Verify against an identity
> and a transparency log, not with `--insecure-ignore-tlog`.

> **In production:** each scanner's privilege is a decision with an owner. The
> Trivy Operator's chart ClusterRole grants `get`, `create` and `update` on
> `secrets` when `operator.accessGlobalSecretsAndServiceAccount` is true, which
> is its default (`templates/rbac/clusterrole.yaml` and `values.yaml` in chart
> 0.38.1, read from the packaged chart and not run in the lab). The lab's
> step 18 checks only `get` and `list`. In the lab, the operator's ServiceAccount can `get` secrets in
> every namespace but cannot `list` them. Prowler's upstream Job mounts host
> directories read-only, and the lab runs Prowler outside the cluster instead.
> Name the approver for each ClusterRole. Refuse write verbs on secrets unless
> the scanner needs them and the approver says so.

> **In production:** pin the inputs that the lab leaves floating, or record
> them. The Trivy Operator pulls its policy bundle, `trivy-checks`, by the
> tag `1` (`values.yaml` in chart 0.38.1), and `kubescape download artifacts`
> fetches the framework files that are current on the day. The bundle records
> the Trivy database version and date, and does not record a version or date
> for the Kubescape files, so a later reader cannot tell which framework
> revision a Kubescape result was judged against. Add that to your own index.

> **In production:** a scan costs load and time. The Trivy node collector runs a
> job on every node unless you pass `--disable-node-collector`, and the feature
> is marked experimental. The operator's compliance cron defaults to every six
> hours, and the lab sets it to every minute so a report appears during the
> run. Pick the cadence and scope for each scanner, and measure the load on
> your own cluster. The guide has no per-run cost figure for these scans.

> **In production:** do not claim a framework the tools cannot show. The
> `cis-1.12` profile checks what that profile covers, and Prowler marks node
> file checks as MANUAL. A green run shows the checks that ran and passed. Say
> which controls were automated, which were manual and which were skipped. Do
> not write "SOC 2 compliant" or "CIS compliant" from scanner output.

> **In production:** keep the segmentation matrix beside the network policies
> in version control, and run it in CI after every change to them, with its
> output kept in the evidence bundle. Remove a debug policy that opens a
> namespace as soon as the debugging ends. The lab's matrix covers 11
> Pod-to-Pod flows on one node, so list the flows your own design allows, and
> the ones it must refuse, before you copy it. It is not the penetration test
> that PCI DSS requirement 11.4.5 asks for.

## Quick Reference

### Gate commands

Re-run the kube-bench gate on a results file and an accepted-failures file.
Read the gate's exit code: 0 is a pass, 1 is a new or expired failure, and 2
means the gate could not read its input, which is also a failed job.

```bash
./kb-gate.sh kb-results.json accepted.txt; echo "gate exit=$?"
```

List the failed kube-bench checks from the JSON result.

```bash
jq -r '.Controls[].tests[].results[]|select(.status=="FAIL")|"\(.test_number) \(.test_desc)"' kb-results.json
```

Run the Kubescape framework scan with a score threshold, from artifacts kept
offline.

```bash
kubescape scan framework nsa,cis-v1.12.0 --use-artifacts-from art \
  --keep-local --kube-context "$ctx" --format json --format-version v2 \
  --output ks-cis.json --compliance-threshold 95 >ks.out 2>ks.err; echo "kubescape exit=$?"
```

Run the Trivy cluster scan against the restricted Pod Security spec, with the
exit code, and write a table.

```bash
trivy k8s "$ctx" --disable-node-collector --skip-images --scanners misconfig \
  --compliance k8s-pss-restricted-0.1 --report summary --format table \
  --exit-code 1 --quiet >trivy-pss.txt 2>trivy-k8s.err; echo "trivy exit=$?"
```

Read the failing controls from the JSON report. On the pinned binary the exit
code alone is not enough.

```bash
jq -r '.SummaryControls[]|select(.TotalFail>0)|"\(.ID) \(.Name) failing=\(.TotalFail)"' trivy-pss.json
```

Check that the downloaded evidence matches its checksums.

```bash
(cd results && sha256sum -c SHA256SUMS)
```

Verify a signed digest with the public key. This is the lab form, the one
that ran in step 41. It passes `--insecure-ignore-tlog` because the lab's
signature, made with an empty signing config, has no transparency log entry.
That makes it right for the lab only. For production, use keyless signing and
verify against an identity and the log, as the production note on signing
describes.

```bash
cosign verify --key cosign.pub --insecure-ignore-tlog \
  "$REG/evidence/bookstore@$D" >verify.json 2>verify.err; echo "cosign verify exit=$?"
```

Check what the operator's ServiceAccount may do with secrets.

```bash
for v in get list; do
  echo "$v secrets in every namespace: $(kubectl auth can-i $v secrets --all-namespaces --as=system:serviceaccount:p18-11-trivy:$SA)"; done
```

### A minimal accepted-failures file

Lines that start with `#` are comments, and every other line is one entry.
The lab's gate reads the first two fields, the check ID and the expiry date,
and treats the rest of the line as the reason. Start the reason with the
owner's name. Test your own gate against a lapsed date before you rely on it,
as step 9 does.

```text
# ID  EXPIRES  OWNER: REASON
1.2.15 2027-03-31 platform-team: kubeadm default, revisit at the next upgrade
```

### The security.example/controls annotation

Put the control IDs on the policy, so that a report can be joined back to
them. The value is a space-separated list of `FRAMEWORK:ID` items, which the
lab's join splits on the spaces. This fragment shows the metadata of a
ClusterPolicy. It is not a manifest to apply on its own.

```yaml
metadata:
  annotations:
    security.example/controls: "CIS-1.12:5.2.2 SOC2:CC6.1 SSDF:PW.9"
```

### Scope and segmentation matrix

The namespace label key is `scope.example/pci`. Its values are `cde`,
`connected` and `out-of-scope`. A Pod must carry the same value as its
namespace, and a Pod with no value is refused. The deny condition of the lab's
policy, as a fragment:

```yaml
deny:
  conditions:
    all:
      - key: "{{ request.object.metadata.labels.\"scope.example/pci\" || 'missing' }}"
        operator: NotEquals
        value: "{{ nsscope }}"
```

```bash
kubectl get ns -L scope.example/pci
```

The matrix file has five bar-separated fields:
`from|to|port|expected|requirement`. The expected answer is ALLOW or DENY. A
DENY is a probe that times out after 3 s. The matrix exits non-zero when any
row differs, and a probe that errors is a mismatch. A flow needs the source's
egress and the destination's ingress to allow it, so a policy that opens one
side changes nothing for a source whose own half is closed. Include one source
from each namespace class, with and without an egress policy.

The matrix is repeatable evidence between the penetration tests that
requirement 11.4.5 asks for. It does not replace them. The lab's matrix has
no row for egress from the CDE to addresses outside the cluster, to the API
server or to a metadata endpoint, and it probes only TCP. The rows tagged
1.3.2 are in-cluster flows. Add those rows before you call the 1.3.2 column
evidence.

### Checklist

- [ ] Read the exit code and the report together. Zero alone is not a pass.
- [ ] Every accepted failure has an owner, a reason and an expiry date.
- [ ] Evidence is keyed by digest, and its checksums are checked.
- [ ] Name the tool, the profile and the controls it ran, and nothing more.
- [ ] A flow you did not test is a flow you cannot show is refused.
- [ ] Re-run the matrix after every network change.
- [ ] Name one source from each class of namespace in the matrix, including
  one with no egress policy.

## Test your understanding

**1. kube-bench exits 0 with 51 warnings. What does that say?**

<details markdown="1">
<summary>Answer</summary>

No check failed. The exit code counts FAIL only, so WARN does not change it.
A WARN needs a person to decide, so 51 warnings are 51 open questions, not 51
passes. Read them to see which need a host file or are manual. The run does
not show that the node is hardened.

</details>

**2. `trivy k8s` exits 0 with FAIL controls in the summary. What do you do?**

<details markdown="1">
<summary>Answer</summary>

Do not take the exit code as a pass. On the pinned binary, the lab saw exit 0
with 9 controls failing in the summary. Read `.SummaryControls[]` from the JSON
report, fail the gate on any `TotalFail` above 0, and record any accepted
control with an owner and an expiry. Report the mismatch as an observation,
since no upstream page documents it.

</details>

**3. The operator's ServiceAccount can get secrets. What is the decision?**

<details markdown="1">
<summary>Answer</summary>

Treat it as a finding, not as a default to accept. First find out whether any
check you have enabled needs to read secrets. If none does, narrow the
ClusterRole, and keep `create` and `update` off `secrets`, which the rendered
chart's ClusterRole grants (see the Production notes).
If the read must stay, record the grant with a reason, an owner and an expiry,
and have the person who approves scanner privileges sign it. A `get` on a named
secret still reads that secret, so "it cannot list" is not enough.

</details>

**4. A checksum matches. What is proved?**

<details markdown="1">
<summary>Answer</summary>

The file you have is byte-identical to the file the checksum list describes,
and that is all. It does not prove who published the file, how it was built,
or that it is safe. A checksum from the same host as the file proves little if
that host is compromised. For publisher identity, check a signature against a
key or identity you trust, and pin the digest you verified.

</details>

**5. Kubescape prints a skipped count for a CIS run. What is in that number?**

<details markdown="1">
<summary>Answer</summary>

It counts the controls the scan could not evaluate from where it ran. Node
file checks such as CIS 1.1.1 need a host scan, and a scan without one skips
them. A skipped control is not a pass. Do not add the skipped count to the
passed count, and read the skipped list before you trust the score.

</details>

**6. The matrix passes 11 of 11. Does that satisfy PCI DSS 11.4.5?**

<details markdown="1">
<summary>Answer</summary>

No. Requirement 11.4.5 asks for a penetration test of the segmentation
controls, by a qualified tester with organizational independence, at least
every 12 months and after any change. The matrix is the repeatable check
between those tests. It shows that the 11 flows behave as the design says. It
does not show that a determined tester cannot get past the boundary.

</details>

**7. A debug policy opens ingress to the CDE, and the matrix still passes.
Why, and is it safe to leave in place?**

<details markdown="1">
<summary>Answer</summary>

It passes because the one out-of-scope source in the matrix still has a
default-deny egress. A flow needs both the source's egress and the
destination's ingress to allow it, so for that source one half changes nothing
the matrix tests. It is not safe to leave. Any namespace with no egress policy
already has its half open, so the debug ingress rule is a breach for it now,
and the matrix misses those flows unless a row names a source there. Add one
source from each class of namespace. With both halves open for `shop`, the
matrix shows 9 of 11. Remove the debug policies, and run the matrix again to
show the boundary is back.

</details>

## Further reading

- kube-bench: [running kube-bench][kb-running] and the
  [v0.16.0 release][kb-release].
- Kubescape: [scanning docs][kubescape-scan] and the
  [v4.0.21 release][kubescape-release].
- Trivy: [Kubernetes target docs][trivy-k8s] and the
  [ClusterComplianceReport CRD][ccr].
- Kyverno: [policy reports][kyverno-reports].
- Prowler: the [Kubernetes provider guide][prowler-k8s].
- [NIST SP 800-218][nist-218], the Secure Software Development Framework.
- [AICPA 2017 Trust Services Criteria][aicpa].
- PCI SSC: the [scoping and network segmentation guidance][pci-scoping]
  (December 2016, written for v3.2) and the [v4.0.1 announcement][pci-v401].
- [SAQ D v4.0][saq-d], the Council's reprint of the requirement text Part 3a
  quotes.
- [45 CFR 164.312 on eCFR][ecfr-312] and the [2025 Security Rule proposed
  rule][nprm].
- Kubernetes: [NetworkPolicy][k8s-netpol] and [taints and
  tolerations][k8s-taint].
- [AWS FIPS endpoints][aws-fips] and the [Kubernetes STIG mirror][stig].

[open-scap]: https://www.open-scap.org/getting-started/
[oscap-manual]: https://static.open-scap.org/openscap-1.3/oscap_user_manual.html
[talos]: https://docs.siderolabs.com/talos
[gha-events]: https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows
[gha-artifacts]: https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts
[kb-running]: https://github.com/aquasecurity/kube-bench/blob/main/docs/running.md
[kb-release]: https://github.com/aquasecurity/kube-bench/releases/tag/v0.16.0
[cis-controls]: https://www.cisecurity.org/controls/cis-controls-list
[cis-k8s]: https://www.cisecurity.org/benchmark/kubernetes
[aicpa]: https://www.aicpa-cima.com/resources/download/2017-trust-services-criteria-with-revised-points-of-focus-2022
[nist-218]: https://csrc.nist.gov/pubs/sp/800/218/final
[nist-218-r1]: https://csrc.nist.gov/pubs/sp/800/218/r1/ipd
[cis-ig]: https://www.cisecurity.org/controls/implementation-groups
[ch05-03]: ../05-security/03-supply-chain.md
[cisa-form]: https://www.cisa.gov/resources-tools/resources/secure-software-development-attestation-form
[cosign-314]: https://github.com/sigstore/cosign/releases/tag/v3.1.4
[kubescape-scan]: https://kubescape.io/docs/scanning/
[kubescape-release]: https://github.com/kubescape/kubescape/releases/tag/v4.0.21
[trivy-k8s]: https://trivy.dev/docs/latest/target/kubernetes/
[ccr]: https://aquasecurity.github.io/trivy-operator/latest/docs/crds/clustercompliance-report/
[kyverno-reports]: https://kyverno.io/docs/policy-reports/
[prowler-k8s]: https://docs.prowler.com/user-guide/providers/kubernetes/getting-started-k8s
[ch05-06]: ../05-security/06-control-plane-and-node-hardening.md
[ch14-17]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[ch15-12]: ../15-day-to-day-production-ops/12-capstone-first-90-days.md
[pci-scoping]: https://listings.pcisecuritystandards.org/documents/Guidance-PCI-DSS-Scoping-and-Segmentation_v1.pdf
[pci-v401]: https://blog.pcisecuritystandards.org/just-published-pci-dss-v4-0-1
[saq-d]: https://listings.pcisecuritystandards.org/documents/PCI-DSS-v4-0-SAQ-D-Service-Provider.pdf
[ecfr-312]: https://www.ecfr.gov/current/title-45/section-164.312
[nprm]: https://www.federalregister.gov/documents/2025/01/06/2024-30983/hipaa-security-rule-to-strengthen-the-cybersecurity-of-electronic-protected-health-information
[k8s-netpol]: https://kubernetes.io/docs/concepts/services-networking/network-policies/
[k8s-taint]: https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/
[aws-fips]: https://aws.amazon.com/compliance/fips
[fedramp-crypto]: https://www.fedramp.gov/2026/providers/rev5/c/cryptographic-module-use/
[stig]: https://cyber.trackr.live/stig/Kubernetes/2/6
[ch02-06]: ../02-networking/06-network-policies.md
[ch02-04]: ../02-networking/04-ingress.md
[ch04-02]: ../04-scheduling/02-affinity-taints-topology.md
[ch05-04]: ../05-security/04-secrets-and-cluster-hardening.md
[ch05-05]: ../05-security/05-kernel-isolation.md
[ch05-07]: ../05-security/07-admission-control-and-policy-as-code.md
[ch05-08]: ../05-security/08-audit-detection-and-incident-response.md
[ch05-01]: ../05-security/01-authn-authz-rbac.md
[ch11-04]: ../11-advanced-production-patterns/04-service-mesh.md
[pci-containers]: https://blog.pcisecuritystandards.org/new-information-supplement-guidance-for-containers-and-container-orchestration-tools
[pci-containers-pdf]: https://docs-prv.pcisecuritystandards.org/Guidance%20Document/Containers%20and%20Container%20Orchestration%20Tools/Guidance-for-Containers-and-Container-Ochestration-Tools-v1_0.pdf

[x1]: ../14-eks-in-production-a-to-z/17-cross-region-dr-account-baseline-90-day-runbook.md
[x2]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48683175123
[x3]: https://github.com/aquasecurity/kube-bench/blob/main/docs/running.md
[x4]: ../05-security/06-control-plane-and-node-hardening.md
[x5]: https://www.cisecurity.org/benchmark/kubernetes
[x6]: ../05-security/10-capstone-attack-and-harden-the-bookstore.md
[x7]: https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows
[x8]: https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts
[x9]: https://www.whitehouse.gov/wp-content/uploads/2026/01/M-26-05-Adopting-a-Risk-based-Approach-to-Software-and-Hardware-Security.pdf
[x10]: https://arpio.io/wp-content/uploads/2020/08/trust-services-criteria.pdf
[x11]: https://nvlpubs.nist.gov/nistpubs/specialpublications/nist.sp.800-218.pdf
[scope-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51048895471
