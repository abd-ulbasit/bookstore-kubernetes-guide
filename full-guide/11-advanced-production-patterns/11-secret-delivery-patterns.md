# Secret delivery patterns: SOPS, Sealed Secrets, CSI, Transit

> Four ways one Bookstore secret reaches a Pod, and what each one leaves
> behind on the way. Two patterns encrypt the value and commit it to Git.
> Two keep the value in a store and deliver a reference. Transit sits beside
> them: the store does the cryptography, and the key never leaves it. The lab
> runs all four on a cluster you own.

**Estimated time:** ~40 min read · ~15 min hands-on

**Prerequisites:** [11.05][c11-05] for ESO and Vault dev mode ·
[05.04][c05-04] for secrets and etcd · [03.02][c03-02] for Secret objects ·
[07.04][c07-04] for GitOps sync · [05.02][c05-02] for the Pod baseline

**Lab tier:** A (kind). Run it only on a cluster you own.

**You'll know after this:**

- name where cleartext exists for each delivery pattern, and for how long
- say which key a SOPS file needs, who holds it, and what a removed recipient
  can still read
- restore a SealedSecret after the controller's key is lost, and show what
  happens without the backup
- tell a CSI mount from a synced Kubernetes Secret, and say when the Secret
  exists
- use a Transit key to encrypt and rewrap, with a token that cannot decrypt
- explain why a CI job should log in with a short-lived JWT, not a stored
  token

<!-- tags: security, secrets, sops, sealed-secrets, csi, vault, openbao -->

## Why this exists

[11.05][c11-05] introduces External Secrets Operator and a Vault dev-mode
server. It also describes SOPS and Sealed Secrets for comparison, and says
that nothing was run. This chapter runs them.

A GitOps team has to answer four questions before a real value enters a
cluster:

- Where does the value live: in Git, in a store, or in both?
- Who decrypts it, and where does the key sit while they do?
- What does a lost key cost, and how is it restored?
- What stays in etcd after the Pod starts?

Most platforms do not pick one pattern. They mix an encrypt-and-commit path,
for values that belong in the repository, with a reference-and-sync path, for
values that already live in a store with its own audit trail. The two paths
fail in different ways, so the team needs to know both.

The lab pins its tools to released versions: sops v3.13.3, KSOPS v4.5.1,
Sealed Secrets 0.41.2 (chart 2.22.0), the Secrets Store CSI driver 1.6.2,
External Secrets Operator 2.12.0, Vault 2.0.4 and OpenBao 2.7.3. The versions
let you check the lab against what it ran. They do not mean the newest
release is the right choice for you.

## Mental model

Each pattern answers two questions: where is the value kept, and who can read
it.

- **Encrypt and commit.** The value is encrypted in the repository. SOPS with
  KSOPS decrypts during the build, in CI or in the GitOps tool, where the age
  key sits. Sealed Secrets decrypts inside the cluster instead, with the
  controller's private key.
- **Reference and sync.** The repository holds only a reference. External
  Secrets Operator reads the store, makes a Secret and refreshes it. The CSI
  driver mounts a file into the Pod, and makes a Kubernetes Secret only when
  `secretObjects` asks for one.
- **Transit is not delivery.** Transit encrypts and decrypts data for an
  application. The value is never handed to the application as a Secret, and
  the key that protects the data never leaves the store.

For every pattern, ask the same three questions. Where does cleartext exist?
For how long? Who holds the key that would open it? SOPS leaves cleartext in
CI memory and then in etcd. Sealed Secrets leaves it in the controller and
then in etcd. ESO and CSI read it from a store, and CSI keeps it in a file
unless `secretObjects` is set.

Two facts from the sources set the stakes. The Sealed Secrets README gives 30
days as the default key renewal period, and says the backup of the controller's
key must be taken again after each renewal, because the file holds private
keys ([README][sealed]). By default the API server also writes resources
to etcd as plain text, with no at-rest encryption
([encryption docs][encrypt-data]).
Encryption at rest is taught in [05.04][c05-04], and this chapter does not
repeat it.

age v1.4.0, released 2026-12-01, makes post-quantum keys the default for
`age-keygen` and warns about legacy keys ([release][age]). A key made with a
newer age is a different key type from one made with an older age, so check
what the tool you feed it expects.

## Threats and controls

Each row is a way a delivery path quietly stops being true. The step column
names the lab step that shows the control.

| Threat | Control | Step | Goes deeper |
|---|---|---|---|
| Plaintext in Git | Encrypt, or commit references | 5, 7 | [07.04][c07-04] |
| Lost key | Back up the key, test the restore | 16-19 | [15.05][c15-05] |
| Removed recipient | Rotate the data key and value | 9-11b | [Prod. notes](#production-notes) |
| A Secret in etcd | Know which patterns leave one | 30 | [05.04][c05-04] |
| Long-lived CI token | Vault JWT with bound claims | 40-45 | [07.03][c07-03] |
| App holds a key | Transit, rewrap-only token | 35-36 | [Part 7](#part-7-vault-transit-a-key-that-never-leaves-vault) |
| CSI needs privilege | One registry exception | 26 | [05.09][c05-09] |
| Licence risk | Same steps on OpenBao | 46-48 | [Part 9](#part-9-openbao-and-the-bsl-change) |

**Plaintext in Git.** An encrypted file is safe to commit only when the values
are encrypted. Step 5 encrypts the values and leaves the keys and metadata
readable, so a reviewer can still see what the file holds. Step 7 is a
deliberate failure: a job without the private key cannot build the manifests.
The other way to keep plaintext out of Git is to commit only a reference, which
is what the sync patterns do. [03.02][c03-02] covers the Secret object itself.

**Lost age or controller key.** Steps 16 to 19 back up the Sealed Secrets key,
lose the cluster state, let a fresh controller make a new key, show the old
SealedSecret refuse to unseal under it, and then restore the backed-up key. The
lesson is the backup, and the restore test that proves it works. A lost SOPS
key has the same cost: step 7 shows a build without the key stopping.

**A removed recipient reads old data.** Removing a recipient from `.sops.yaml`
does not make a copy that was already committed unreadable. Steps 9 to 11b show
the difference. Removing a recipient keeps the data key, and only rotating the
data key changes every encrypted value. If the old value must stop working,
rotate the value as well.

**A Secret in etcd.** A pattern that ends in a Secret object leaves cleartext in
etcd. Step 30 reads etcd directly, one prefix per pattern, so the reader sees
which patterns leave a Secret. Step 30b shows a second leak: client-side apply
also wrote the value into the last-applied annotation, and server-side apply
does not.

**Long-lived Vault token in CI.** A token stored as a CI secret works until
someone rotates it, and it works for anyone who copies it. Steps 40 to 45
replace it with a JWT from the CI provider and a Vault role bound to one
repository, one branch and one workflow. [07.03][c07-03] covers the pipeline
side. The deliberate failures do the teaching: step 42 offers a job from
another repository and a job on a feature branch, step 43 offers the right
claims to the wrong audience, and step 45 offers a token the lab signed to the
mount that trusts GitHub's keys.

**An app holding a usable key.** If an app can decrypt, a stolen app is a stolen
key. Steps 35 and 36 give the app a token that may rewrap but may not decrypt.
Rewrap moves ciphertext to the latest key version without revealing the
plaintext, and step 36 shows the same token refused on decrypt.

**A CSI node plugin needs a privileged namespace.** The driver's node plugin
mounts host paths, and the Pod Security `restricted` profile forbids `hostPath`
([standard][pss]). Step 26 gives the driver its own namespace, labelled
privileged, and the chapter records that as one registry exception with an
expiry. The other namespaces keep `restricted`.

**Licence risk of the store.** A team that builds on a store it may have to
leave needs a tested path off it. Steps 46 to 48 run OpenBao 2.7.3 in dev mode,
repeat the Transit steps against it, and show a token prefix that differs, so
a client that parses the prefix misreads one of the two servers. The licence
history is in [Part 9](#part-9-openbao-and-the-bsl-change).

## Diagrams

### Diagram A: four delivery paths to the Pod (Mermaid)

The same Bookstore value can reach the Pod four ways, and each path has a
place where cleartext exists. The dashed arrows are optional: the CSI driver
makes the Secret only with `secretObjects`, and the reference nodes are inputs,
not values. Transit is absent because it does not deliver the value.

```mermaid
flowchart LR
    subgraph repo["Git repository"]
        sopsfile["SOPS file: values encrypted"]
        sealed["SealedSecret: encrypted for one name and namespace"]
        esref["ExternalSecret: reference only"]
        spc["SecretProviderClass: reference only"]
    end

    subgraph ci["CI or GitOps tool"]
        ksops["kustomize build with KSOPS and the age key"]
    end

    vault["Vault or OpenBao: holds the Bookstore value"]

    subgraph cluster["Cluster"]
        ctrl["Sealed Secrets controller: holds its private key"]
        eso["External Secrets Operator"]
        csi["Secrets Store CSI driver with Vault provider"]
        s1["Secret: cleartext in etcd"]
        s2["Secret: cleartext in etcd"]
        s3["Secret: cleartext in etcd"]
        s4["Secret: only with secretObjects"]
        file["Mounted file: cleartext on tmpfs"]
        pod["Pod"]
    end

    sopsfile --> ksops --> s1 --> pod
    sealed --> ctrl --> s2 --> pod
    vault --> eso --> s3 --> pod
    esref -.-> eso
    spc -.-> csi
    vault --> csi --> file --> pod
    csi -.-> s4 -.-> pod
```

Path one is SOPS with KSOPS: cleartext exists in CI memory during the build,
then in etcd. Path two is Sealed Secrets: the SealedSecret is ciphertext in
Git, and cleartext appears once the controller decrypts it in the cluster. Path
three is ESO: the store holds the value, and ESO refreshes the Secret. Path four
is the CSI driver: the mounted file is cleartext in the Pod, and a Kubernetes
Secret exists only when `secretObjects` asks for one.

### Diagram B: DEK and KEK (ASCII)

Envelope encryption uses two keys. The data encryption key (DEK) encrypts the
data. The key encryption key (KEK) wraps the DEK. The wrapped DEK is stored
beside the ciphertext, and the KEK never leaves the key store. The Kubernetes
KMS provider docs put it this way: "The DEKs are encrypted with a key encryption
key (KEK) that is stored and managed in a remote KMS" ([KMS provider][kms]).

```
                     +------------------------------+
                     | KEK (key encryption key)     |  never leaves the
                     +------------------------------+  key store
                                    |
                                    | wraps the DEK (unwraps it on read)
                                    v
  +------------------------------+  +------------------------------+
  | DEK (data encryption key)    |  | wrapped DEK                  |
  | encrypts the data            |  | stored beside the ciphertext |
  +------------------------------+  +------------------------------+

  plaintext  --[DEK]-->  ciphertext

  stored:  ciphertext  +  wrapped DEK
```

The three marks show where the guide uses this shape.

- **[1] KMS v2 for etcd.** The API server's KMS provider encrypts resources with
  a DEK, and the KEK sits in the remote KMS. The etcd and at-rest work is in
  [05.04][c05-04]. The KMS v2 page notes that it caches unwrapped DEKs in the
  clear, so the cache is a place where cleartext sits.
- **[2] Transit `datakey` (step 39).** Transit hands out a data key in two
  forms. `datakey/plaintext` returns the plaintext key and its ciphertext, and
  `datakey/wrapped` returns only the ciphertext. The key that wraps the DEK is
  the Transit key, and it never leaves Vault ([Transit][vault-transit],
  [API][vault-transit-api]).
- **[3] The SOPS data key, wrapped per recipient (step 5).** SOPS encrypts the
  values with a data key, and that data key is wrapped for each recipient. For
  SOPS the KEK is a recipient's age key. It lives with the build or the GitOps
  controller, not in a remote store ([age keys][sops-age]). Step 11b shows that
  removing a recipient keeps the data key.

The shape is what the reader needs. The KMS v2 and Transit implementations add
caching, versioning and access checks that this diagram leaves out.

## Hands-on: one Bookstore secret, four ways

**Run it with its script.** The blocks below show what
[labs/11-11.sh](../examples/security-lab/labs/11-11.sh) runs, so do not paste
them as they stand.

This part runs one database password, the catalog service's, through four
delivery paths. It then reads etcd after each, rotates the value, and runs
Transit, a JWT login and OpenBao against the same Vault. Each Part is a
stretch of the lab script, and the Step numbers are the script's.

To rerun it, build a kind cluster from
`examples/security-lab/kind/cluster-restricted-default.yaml`, then run this from
the guide root. The cluster must not already run Sealed Secrets, the Secrets
Store CSI driver or External Secrets, because the lab installs its own and
removes them at the end.

```sh
bash examples/security-lab/labs/11-11.sh
```

Commands are in `bash` blocks, and a line that starts with `$` is where the
script printed a command. Each output block is copied from the lab transcript.
A line `# ...` marks a line left out. A step that fails on purpose is labelled
as a deliberate failure. The blocks of the Parts below report what
`labs/11-11.sh` ran, with its own helpers, variables and generated files, so
read them and run the script rather than typing them.

### Lab header

- **Tier A.** kind v0.33.0, node Kubernetes v1.37.0, kubectl v1.37.2, Helm
  v3.22.1, on a GitHub Actions runner (4 vCPU, 16 GiB). Run it only on a
  cluster you own.
- **Versions.** sops 3.13.3, age 1.4.0, KSOPS 4.5.1, kustomize 5.8.3, kubeseal
  0.41.2 (Sealed Secrets chart 2.22.0), Vault 2.0.4 (chart 0.34.1), Vault CSI
  provider 1.7.4, Secrets Store CSI driver 1.6.2, ESO 2.12.0, OpenBao 2.7.3,
  busybox 1.36. The Vault and ESO pins match [11.05](05-secrets-at-scale.md).
  Vault chart 0.35.0 (Vault 2.2.2) and ESO chart 2.15.0 are newer, and the
  lab keeps the older pair on purpose.
- **Run.** The job took 5 min 50 s. Four runs completed and one was cancelled.
  [Run 48671970963][run] is the one this chapter quotes.
- **Script and evidence.** The script is `examples/security-lab/labs/11-11.sh`.
  Its transcript is `examples/security-lab/evidence/11-11.txt`. The cluster
  input was `kind`, the cluster the generic runner job builds.
- **Cleanup.** The script removes the ten `p11-11-*` namespaces, then the chart
  CRDs, RBAC and the CSIDriver. It lists anything left over. The final run
  listed none.
- **Needs a clean cluster.** Step 3 refuses to start if the cluster already has
  the Sealed Secrets, Secrets Store CSI or External Secrets CRDs, or the
  `secrets-store.csi.k8s.io` CSIDriver, that an earlier p11-11 install did not
  create. Cleanup deletes only cluster-scoped objects that this run installed.
- **Scope.** A kind node is a container. Vault runs in dev mode, with the root
  token `root`, in memory and over HTTP. That is the same deliberate exception
  [11.05](05-secrets-at-scale.md) makes. Nothing reaches a cloud.
- **What did not work the first time.**
  - Two `awk` one-liners in the first runner run lost their `$1` to the shell
    in an unquoted here-document and printed syntax errors. They became a
    function.
  - The etcd probe showed the SOPS Secret with the password on two lines. Step
    30b explains why and shows one line.
  - The fourth run timed the rotations one after another, so ESO and CSI both
    read 89 seconds. The final run starts the three waits together (8, 45 and
    86 seconds).
  - In the fourth run the PushSecret deletion timed out, because the Vault
    policy had no `delete`. Steps 25b and 25c now show that on purpose.
  - Vault 2.0.4 warns that a role has no audience. The ESO role now sets
    `audience=vault`, and the CSI role does not, so the warning stays.
  - One run started before the push of the fixed script finished, and it was
    cancelled.

### Part 0: tools and charts, checked against their published SHA-256

Every tool and chart the lab installs is checked before use. The check compares
the file's SHA-256 with a value the project publishes. sops, kubeseal, KSOPS and
kustomize publish a checksum file with each release. age publishes none, so the
lab uses the SHA-256 that GitHub reports as the asset digest for the release.
The charts use the digest in the repository index. ESO uses the digest of its
release asset. A mismatch stops the script before anything from that file is
used.

- sops: [v3.13.3 release][rel-sops]
- age: [v1.4.0 release][age]
- KSOPS: [v4.5.1 release][rel-ksops]
- kustomize: [v5.8.3 release][rel-kustomize]
- kubeseal: [v0.41.2 release][rel-sealed]
- Sealed Secrets chart: [repository index][idx-sealed]. The older
  bitnami-labs.github.io address answers "Site not found", so use this one.
- Secrets Store CSI driver chart: [repository index][idx-csi]
- Vault chart: [repository index][idx-vault]
- ESO chart: [helm-chart-2.12.0 release][rel-eso]

Step 1 downloads the tools at their pinned releases and checks each one. The
lab prints one line per file.

<!-- gate: output -->
```
sha256 ok  e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b  sops
sha256 ok  63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd  age.tgz
sha256 ok  666b5db6788ad1dedb56e2d97064e1cc3779aa77bbd6f4b56b62beeb1941ed79  kubeseal.tgz
sha256 ok  9641e03a301bf2fc4b98d0e837a0351e1ca443ecd7a68b25e6af2149fbb2ef30  ksops.tgz
sha256 ok  cb9e31198d3f63b44848bd0afc4c8efc56e6cfef9c93a4a39a211940e6decd61  kustomize.tgz
```

The installed tools report their versions:

```bash
$ sops --version 2>&1 | head -1; age --version; kubeseal --version; kustomize version; helm version --short
```

<!-- gate: output -->
```
sops 3.13.3 (latest)
v1.4.0
kubeseal version: 0.41.2
v5.8.3
v3.22.1+gd6c1a0e
```

Step 2 pulls the four charts at their pinned versions and checks each archive
against the digest in its repository index.

<!-- gate: output -->
```
sha256 ok  1ed23bb224652aa6c8477979d4bddccd207205b27b12b120f62f360890c80606  sealed-secrets-2.22.0.tgz
sha256 ok  df4c37fac32496892ff1e1d6fd7954d3a402cc7b1b2b4c2226af11b8a57564c4  vault-0.34.1.tgz
sha256 ok  edd883f72bc915ca37c0cf0ca303de47ec15a13b281dd80282a2be271d322738  secrets-store-csi-driver-1.6.2.tgz
sha256 ok  4b584136b7311c0af8c8719d377cc5b1a7ef12c2de18f1fdb30614eab75bdeb3  external-secrets-2.12.0.tgz
```

Step 3 checks that no `p11-11` namespace from an earlier run is left. The
kubectl context must start with `kind-`.

<!-- gate: output -->
```
none left
```

#### The namespaces

Every namespace is labelled `restricted` before anything is installed in it.
The script's `restricted_ns` function applies the manifest below, with the
namespace name changed, to nine namespaces. The tenth, `p11-11-csi`, is the
exception in Step 26. `p11-11-sops`, `p11-11-sealed`, `p11-11-eso-app`,
`p11-11-csi-file`, `p11-11-csi-sync` and `p11-11-bao` also get the
`deny_all` policy below it, a default-deny for ingress and egress. Vault gets
its own policy in Step 22. The operator namespaces (`p11-11-sealed-ctl` and
`p11-11-eso`) get no network policy, for the reason given there.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-11-sops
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
  namespace: p11-11-sops
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
```

### Part 1: SOPS with an age key, delivered by KSOPS

The password is written once, as a plain Kubernetes Secret. SOPS encrypts only
its values. KSOPS decrypts them inside `kustomize build`, in the memory of the
job that runs it. The cluster never sees the encrypted file. It receives the
plain Secret that the build produced.

Step 4 makes an age key pair. The private key stays in the lab directory, and
the script never prints it. Only a prefix of the public key and the length of
the recipient are shown.

age 1.4.0 makes post-quantum keys by default. The recipient is a hybrid key,
ML-KEM-768 with X25519, and it starts with `age1pq1`. It is about 1960
characters long, so the lab prints a prefix and the length. Passing `-pq=false`
to `age-keygen` makes a classic X25519 key instead. The release notes are at
[age v1.4.0][age].

```bash
$ age-keygen -o age.key 2>&1 | cut -c1-24
$ printf 'recipient prefix: %s, length %s\n' "$(age-keygen -y age.key | cut -c1-8)" "$(age-keygen -y age.key | wc -c | tr -d ' ')"
$ grep -c '^AGE-SECRET-KEY' age.key
```

<!-- gate: output -->
```
Public key: age1pq1wuvpl
recipient prefix: age1pq1w, length 1960
1
```

The plaintext Secret is the lab's input. Its password is the lab's sentinel, a
fixed string the script can count, not a credential. `.sops.yaml` is SOPS's
own file, not a Kubernetes object. Its `creation_rules` say which fields to
encrypt and for which recipient. `encrypted_regex: '^(data|stringData)$'`
leaves `apiVersion`, `kind`, `metadata` and `type` readable. The script
writes the recipient in place of the placeholder. The `path_regex`
`secret.*\.yaml$` matches `secret.yaml` and `secret.enc.yaml`, so the same
rule applies when `sops updatekeys` runs against the encrypted file in Step 9.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: bookstore-db
  namespace: p11-11-sops
type: Opaque
stringData:
  POSTGRES_USER: bookstore
  POSTGRES_PASSWORD: lab-sentinel-7f3a91
  POSTGRES_DB: bookstore
```

```yaml
# .sops.yaml, a fragment: it is SOPS configuration, not a Kubernetes object
creation_rules:
  - path_regex: secret.*\.yaml$
    encrypted_regex: '^(data|stringData)$'
    age: <the age1pq1 recipient from step 4>
```

Step 5 encrypts the values. The sentinel is not in the encrypted file, so the
count of matches is 0.

```bash
$ cut -c1-60 .sops.yaml | sed 's/age1pq1[a-z0-9]*/age1pq1.../'
$ sops encrypt secret.yaml > secret.enc.yaml
$ grep -c "$SENT" secret.enc.yaml
$ grep -E '^(apiVersion|kind|type|stringData|    name|    namespace|    POSTGRES_[A-Z]+):|^sops:|^    (encrypted_regex|mac|version):' secret.enc.yaml | cut -c1-72
```

<!-- gate: output -->
```
creation_rules:
  - path_regex: secret.*\.yaml$
    encrypted_regex: '^(data|stringData)$'
    age: age1pq1...
0
apiVersion: v1
kind: Secret
    name: bookstore-db
    namespace: p11-11-sops
type: Opaque
stringData:
    POSTGRES_USER: ENC[AES256_GCM,data:JyO87ZcyzCJk,iv:RmxoYSAyKnof6ixN5
    POSTGRES_PASSWORD: ENC[AES256_GCM,data:bKfQltfsdhCBZSBlWSI9C4GhTQ==,
    POSTGRES_DB: ENC[AES256_GCM,data:m4RaKA6GV6Ta,iv:/AEiZz2cbJWK3b34p6j
sops:
    encrypted_regex: ^(data|stringData)$
    mac: ENC[AES256_GCM,data:sQshrS7n+4KW87rI82hYozbPYbyPAGtyKg/5IQd3EDe
    version: 3.13.3
```

Only the values under `stringData` are encrypted. The unencrypted fields are
still added to the file's MAC, so an edit to them is detected too. The
[SOPS common operations guide][sops-ops]
describes the `--encrypted-regex` form of this command.

Step 6 is the KSOPS build. KSOPS is a kustomize exec plugin. The generator
file names the encrypted file, and the kustomization runs the generator. The
generator's shape follows the [KSOPS README][ksops].

```yaml
apiVersion: viaduct.ai/v1
kind: ksops
metadata:
  name: bookstore-db
  annotations:
    config.kubernetes.io/function: |
      exec:
        path: ksops
files:
  - ./secret.enc.yaml
```

The kustomization is a fragment, because the lab's `kustomization.yaml` has
only the `generators` list:

```yaml
generators:
  - gen.yaml
```

The build needs both plugin flags. It prints the decrypted Secret, and the grep
keeps only the lines that matter here.

```bash
$ kustomize build --enable-alpha-plugins --enable-exec . | grep -E '^(kind|  name|  namespace)|POSTGRES_PASSWORD'
```

<!-- gate: output -->
```
kind: Secret
  name: bookstore-db
  namespace: p11-11-sops
  POSTGRES_PASSWORD: lab-sentinel-7f3a91
```

The password shown is the lab's sentinel, not a real credential. The grep prints
the decrypted value only so that the reader can see it. A real job pipes the
build straight into `kubectl apply`, as step 8 does, and prints nothing.

Step 7 is a deliberate failure. A job without the private key cannot build the
manifests. Here `SOPS_AGE_KEY_FILE` points at `/dev/null`, so SOPS has no
identity to try.

```bash
$ SOPS_AGE_KEY_FILE=/dev/null kustomize build --enable-alpha-plugins --enable-exec . 2>&1 | head -3 | cut -c1-200
```

<!-- gate: output -->
```
failed to evaluate function: error decrypting file "./secret.enc.yaml" from manifest.Files: trouble decrypting file: Error getting data key: 0 successful groups required, got 0unable to generate manif
Error: couldn't execute function: exit status 1
```

The build stops with an error, so no manifest reaches the cluster.

Step 8 applies the built Secret and reads it from a Pod. The script generates
every consumer Pod in this chapter with one function, `consumer`, and only the
namespace, the volume and an optional `env` entry change. The Pod follows the
baseline from [01.01](../01-core-workloads/01-pods.md#baseline). It runs as UID
65534 with a read-only root filesystem and a writable `emptyDir` at `/tmp`. The
`catalog` ServiceAccount is its own, and the Pod mounts no API token. The
password arrives as a Secret volume, not as an environment variable, and
`fsGroup` gives the volume's files the Pod's group.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p11-11-sops
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: p11-11-sops
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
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
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: db
      secret:
        secretName: bookstore-db
```

The Secret volume turns each key into a file, so the password is at
`/run/secrets/db/POSTGRES_PASSWORD`. The Pod runs as a non-root user, and its
root filesystem is read-only, so a process inside it cannot change the image's
files.

```bash
$ kustomize build --enable-alpha-plugins --enable-exec . | kubectl apply -f -
```

<!-- gate: output -->
```
secret/bookstore-db created
```

```bash
$ kubectl apply -f catalog.yaml && kubectl -n p11-11-sops wait --for=condition=Ready pod/catalog --timeout=120s
```

<!-- gate: output -->
```
serviceaccount/catalog created
pod/catalog created
pod/catalog condition met
```

```bash
$ kubectl -n p11-11-sops exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD
```

<!-- gate: output -->
```
lab-sentinel-7f3a91
```

Step 9 adds a second recipient to the file, then removes it. The script makes
a second age key, `age2.key`, and edits the `age:` line of `.sops.yaml` to hold
both recipients. `sops updatekeys` reads the recipients from `.sops.yaml` and
rewrites the file to match. Before the removal, the file has two recipients,
and the second key can read it. The lab keeps a copy of the file at that
point.

```bash
$ sops updatekeys -y secret.enc.yaml >/dev/null 2>&1; echo "updatekeys exit=$?"
$ grep -c 'recipient:' secret.enc.yaml
$ cp secret.enc.yaml secret.with-two.enc.yaml
$ SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.enc.yaml
```

<!-- gate: output -->
```
updatekeys exit=0
2
lab-sentinel-7f3a91
```

The script then restores the one-recipient `age:` line and runs `updatekeys`
again. The file has one recipient.

```bash
$ sops updatekeys -y secret.enc.yaml >/dev/null 2>&1; echo "updatekeys exit=$?"
$ grep -c 'recipient:' secret.enc.yaml
```

<!-- gate: output -->
```
updatekeys exit=0
1
```

Step 10 is a deliberate failure. The removed key is tried against the new file,
and it cannot open the file.

```bash
$ SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.enc.yaml 2>&1 | head -2 | cut -c1-160
```

<!-- gate: output -->
```
Failed to get the data key required to decrypt the SOPS file.
```

Step 11 tries the same removed key against the copy that was committed before
the removal. That copy still opens, because its data key was wrapped for the
removed recipient's key.

```bash
$ SOPS_AGE_KEY_FILE="$work/age2.key" sops decrypt --extract '["stringData"]["POSTGRES_PASSWORD"]' secret.with-two.enc.yaml
```

<!-- gate: output -->
```
lab-sentinel-7f3a91
```

Step 11b shows what removal does to the ciphertext. Removing a recipient keeps
the data key, so the encrypted password line does not change. Rotating the
data key changes every encrypted value. The lab compares the password line
before and after each change.

```bash
$ diff <(grep POSTGRES_PASSWORD secret.with-two.enc.yaml) <(grep POSTGRES_PASSWORD secret.enc.yaml) >/dev/null && echo 'password line after removal: identical to the committed copy'
$ sops rotate -i secret.enc.yaml; echo "rotate exit=$?"
$ diff <(grep POSTGRES_PASSWORD secret.with-two.enc.yaml) <(grep POSTGRES_PASSWORD secret.enc.yaml) >/dev/null || echo 'password line after rotate: differs from the committed copy'
```

<!-- gate: output -->
```
password line after removal: identical to the committed copy
rotate exit=0
password line after rotate: differs from the committed copy
```

Removing a recipient does not take back what that recipient has already read.
The removed key still opens every copy of the file made before the removal,
including the committed one. To cut off a key, rotate the data key with
`sops rotate`, and treat any value that key could read as exposed.

The plain Secret is what the cluster stores. By default the API server writes
resources to etcd as plain text, with no at-rest encryption. The
[encryption at rest guide][encrypt-data] covers the setting that changes that.
Step 30 reads etcd to show it. The age private key also has to be on the
machine where the build runs, and it needs its own backup.

The lab applies the built Secret with `kubectl`. It does not run the Flux or
Argo CD setup that would decrypt the same file, so
[Cited, not run](#cited-not-run) lists both with their sources.

### Part 2: Sealed Secrets, and the loss of the controller key

Sealed Secrets takes a different route from SOPS. The value is encrypted
against a public certificate on your workstation, the encrypted file goes
into Git, and a controller in the cluster holds the private key that opens
it. The file opens only with the controller's private key, and CI never
needs that key.

Steps 12 to 14 install the controller, seal one Secret and apply it. Step 15
is a deliberate failure with a renamed copy. Steps 16 to 19 back up the
controller key, lose it, and restore it. Step 18 is a deliberate failure too,
and with the backup it is the reason this part exists.

#### Steps 12 to 14: install the controller, seal a Secret, apply it

Step 12 puts the controller in the `p11-11-sealed-ctl` namespace, labelled
`restricted` like every namespace in this chapter. The chart is 2.22.0, and
Step 2 checked its archive against the SHA-256 in the chart repository index.
The controller is 0.41.2, and its image is pinned by digest, with the tag kept
in front of the digest so a reader can see the version at a glance.

The chart's own security context meets `restricted`, so the install sets
no extra values beyond the name and the image. `fullnameOverride` matters.
The README says `kubeseal` does not find the controller without
`fullnameOverride=sealed-secrets-controller` ([README][sealed]).

```bash
$ helm install sealed-secrets-controller charts/sealed-secrets-2.22.0.tgz -n p11-11-sealed-ctl \
  --set-string fullnameOverride=sealed-secrets-controller \
  --set image.tag='0.41.2@sha256:e63ec6ec2b12a471bf781081bd370a93ca7b7b3999e5b9243341379aeb801d0b' --wait --timeout 240s | head -6
$ kubectl -n p11-11-sealed-ctl get pods
$ kubectl -n p11-11-sealed-ctl get secret -l sealedsecrets.bitnami.com/sealed-secrets-key --no-headers | wc -l | tr -d ' '
```

<!-- gate: output -->
```
NAME: sealed-secrets-controller
LAST DEPLOYED: Thu Dec 10 23:25:27 2026
NAMESPACE: p11-11-sealed-ctl
STATUS: deployed
REVISION: 1
TEST SUITE: None
```

<!-- gate: output -->
```
NAME                                        READY   STATUS    RESTARTS   AGE
sealed-secrets-controller-c7dd95fc4-7pgx9   1/1     Running   0          4s
1
```

The last line is the count of key Secrets in the controller's namespace. After
install there is one, labelled
`sealedsecrets.bitnami.com/sealed-secrets-key`. The controller generated it
on first start. The reader never creates it.

Step 13 fetches the controller's public certificate and seals a Secret
offline. The lab's shell variable `SENT` holds the sentinel password, so the
check can count how often that plaintext shows up in the output file.

```bash
$ kubeseal --controller-name sealed-secrets-controller --controller-namespace p11-11-sealed-ctl --fetch-cert > pub.pem; echo "cert exit=$?"
head -1 pub.pem
kubectl create secret generic bookstore-db -n p11-11-sealed --dry-run=client -o yaml \
  --from-literal=POSTGRES_USER=bookstore --from-literal=POSTGRES_PASSWORD="$SENT" --from-literal=POSTGRES_DB=bookstore \
  | kubeseal --cert pub.pem --format yaml > sealed.yaml
grep -c "$SENT" sealed.yaml
grep -E '^(apiVersion|kind):|^  name:|^  namespace:|^    (POSTGRES_[A-Z]+):' sealed.yaml | cut -c1-72
```

<!-- gate: output -->
```
cert exit=0
-----BEGIN CERTIFICATE-----
0
apiVersion: bitnami.com/v1alpha1
kind: SealedSecret
  name: bookstore-db
  namespace: p11-11-sealed
    POSTGRES_DB: AgCHBptvh3Ue1Ns8gTbbYEvdPbrUwmWeGsZ5CP5zfpiwYM5HIsDXJt2
    POSTGRES_PASSWORD: AgC4I2Lv3yG/uJ1zbfCnpu0fX/vtTEWR7zUe1yn43Ds0P8Lin
    POSTGRES_USER: AgA2Arp005Hy9lcL1CLmqpCxn9Q4wi/RUP6RQUfVeXsfljRPjAmJt
```

The `0` is the number of times the plaintext password appears in
`sealed.yaml`. Each value is now ciphertext. The `kubeseal` step needs only
the public certificate, so a laptop or a CI job can seal without any access
to the cluster.

The file is a `SealedSecret`, not a Secret. Step 14 applies it, and the
controller decrypts it and creates the Secret of the same name:

```bash
$ kubectl apply -f sealed.yaml
$ until_ok 60 "kubectl -n p11-11-sealed get secret bookstore-db"
$ kubectl -n p11-11-sealed get sealedsecret,secret
```

<!-- gate: output -->
```
sealedsecret.bitnami.com/bookstore-db created
NAME                                    STATUS   SYNCED   AGE
sealedsecret.bitnami.com/bookstore-db            True     1s

NAME                  TYPE     DATA   AGE
secret/bookstore-db   Opaque   3      1s
```

The `SYNCED True` column means the controller decrypted the file and wrote
the Secret. The lab then starts the Step 8 Pod in `p11-11-sealed`, the same
manifest with that namespace, and reads the password from the mounted file.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p11-11-sealed
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: p11-11-sealed
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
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
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: db
      secret:
        secretName: bookstore-db
```

The read returns the sentinel, so the Pod reads the value the controller
produced.

<!-- gate: output -->
```
serviceaccount/catalog created
pod/catalog created
pod/catalog condition met
# ...
lab-sentinel-7f3a91
```

#### Step 15: the strict scope binds name and namespace

Sealed Secrets has three scopes. The default, `strict`, binds the ciphertext
to one name and one namespace, so the file opens only when it is applied as
the same object. The other two are opt-in, set by annotations on the
`SealedSecret`. The README names them as
`sealedsecrets.bitnami.com/namespace-wide` and
`sealedsecrets.bitnami.com/cluster-wide`. The lab does not run either one.
Read the [README][sealed] before you pick a scope.

Step 15 tests the default. The script runs a `sed` silently, so it has no `$`
line. It copies `sealed.yaml` to
`sealed-renamed.yaml` and changes the two `name` fields to `renamed-db`, the
one under `metadata` and the one under `spec.template.metadata`. The ciphertext
is untouched.

```bash
sed 's/^  name: bookstore-db/  name: renamed-db/; s/^      name: bookstore-db/      name: renamed-db/' sealed.yaml > sealed-renamed.yaml
kubectl apply -f sealed-renamed.yaml
sleep 8
kubectl -n p11-11-sealed get secret renamed-db 2>&1 | head -2
kubectl -n p11-11-sealed get sealedsecret renamed-db -o jsonpath='{.status.conditions[*].type}{" "}{.status.conditions[*].status}{"\n"}{.status.conditions[*].message}{"\n"}' | cut -c1-200
```

<!-- gate: output -->
```
sealedsecret.bitnami.com/renamed-db created
Error from server (NotFound): secrets "renamed-db" not found
Synced False
no key could decrypt secret (POSTGRES_DB, POSTGRES_PASSWORD, POSTGRES_USER)
```

The controller refuses to decrypt. No Secret appears, and the
`SealedSecret` reports `Synced False` with the message above. The message
names the three keys, so you can see which values failed. The fix is never
to edit the ciphertext. Seal the value again, with the name and namespace
you want the Secret to have.

#### Steps 16 to 19: back up the key, lose it, restore it

The controller key is the only thing that opens a `SealedSecret`. The
ciphertext in Git is useless without it. Step 16 backs up the key with a
label selector, then deletes the controller, the key and the live
`SealedSecret`.

The `sed` removes the `uid`, `resourceVersion` and `creationTimestamp`
fields. Those belong to one cluster's object history. Without them, the file
can be applied to a rebuilt cluster.

```bash
$ kubectl -n p11-11-sealed-ctl get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml | sed '/^ *\(uid\|resourceVersion\|creationTimestamp\): /d' > sealed-key-backup.yaml
grep -c '^  kind: Secret' sealed-key-backup.yaml
helm uninstall sealed-secrets-controller -n p11-11-sealed-ctl --wait | head -2
kubectl -n p11-11-sealed-ctl delete secret -l sealedsecrets.bitnami.com/sealed-secrets-key
kubectl -n p11-11-sealed delete sealedsecret bookstore-db
kubectl -n p11-11-sealed delete pod catalog --wait=false
kubectl -n p11-11-sealed get sealedsecret,secret 2>&1 | head -3
```

The lab waits until `bookstore-db` is gone before it reads the state. The wait
loop is not shown above.

<!-- gate: output -->
```
1
release "sealed-secrets-controller" uninstalled
secret "sealed-secrets-keyxv227" deleted from p11-11-sealed-ctl namespace
sealedsecret.bitnami.com "bookstore-db" deleted from p11-11-sealed namespace
pod "catalog" deleted from p11-11-sealed namespace
No resources found in p11-11-sealed namespace.
```

Do not print `sealed-key-backup.yaml` to a terminal, and do not commit it. The
file holds the private key, so it is itself a secret.

Step 17 is a clean install. A fresh controller starts and generates a new key.
It has no way to know the old one.

```bash
$ helm install sealed-secrets-controller charts/sealed-secrets-2.22.0.tgz -n p11-11-sealed-ctl \
  --set-string fullnameOverride=sealed-secrets-controller \
  --set image.tag='0.41.2@sha256:e63ec6ec2b12a471bf781081bd370a93ca7b7b3999e5b9243341379aeb801d0b' --wait --timeout 240s | head -2
```

<!-- gate: output -->
```
NAME: sealed-secrets-controller
LAST DEPLOYED: Thu Dec 10 23:25:44 2026
```

Step 18 is the deliberate failure. Apply the old `sealed.yaml`, the file
from step 13, under the new key.

```bash
$ kubectl apply -f sealed.yaml
sleep 10
kubectl -n p11-11-sealed get secret bookstore-db 2>&1 | head -2
kubectl -n p11-11-sealed get sealedsecret bookstore-db -o jsonpath='{.status.conditions[*].message}{"\n"}' | cut -c1-200
```

<!-- gate: output -->
```
sealedsecret.bitnami.com/bookstore-db created
Error from server (NotFound): secrets "bookstore-db" not found
no key could decrypt secret (POSTGRES_DB, POSTGRES_PASSWORD, POSTGRES_USER)
```

The same ciphertext that worked in step 14 now fails. Nothing about the file
changed. The key it was sealed against is gone, and the new controller
cannot open it. This is the failure a team meets after a cluster rebuild
without a key backup: every `SealedSecret` in Git is still there, and none of
them open.

Step 19 restores the backup. Delete the new key, apply the saved file, and
restart the controller so it reads the restored key. Then apply nothing new:
the same `SealedSecret` unseals on its own.

```bash
$ kubectl -n p11-11-sealed-ctl delete secret -l sealedsecrets.bitnami.com/sealed-secrets-key
kubectl apply -f sealed-key-backup.yaml
kubectl -n p11-11-sealed-ctl rollout restart deployment/sealed-secrets-controller
kubectl -n p11-11-sealed-ctl rollout status deployment/sealed-secrets-controller --timeout=120s
kubectl -n p11-11-sealed get secret bookstore-db
```

The lab waits for the Secret to appear before it reads the state. That wait
loop is not shown above.

<!-- gate: output -->
```
secret "sealed-secrets-keynp5ns" deleted from p11-11-sealed-ctl namespace
secret/sealed-secrets-keyxv227 created
deployment.apps/sealed-secrets-controller restarted
Waiting for deployment "sealed-secrets-controller" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "sealed-secrets-controller" rollout to finish: 1 old replicas are pending termination...
deployment "sealed-secrets-controller" successfully rolled out
NAME           TYPE     DATA   AGE
bookstore-db   Opaque   3      10s
```

The restored key is `sealed-secrets-keyxv227`, the same name the controller
deleted in step 16. The `SealedSecret` was never changed, and it unseals.

This is the disaster-recovery incident in miniature. The cluster is gone, the
manifests in Git survive, and the only thing that makes them work again is
the controller key. A team that has not backed the key up has encrypted
secrets it cannot open after a rebuild. A team that has backed it up has one
more secret to protect.

#### What the README says that the lab did not run

The lab ran one controller and one key, and it did not run the parts of the
operating model the README describes. Read these before you put Sealed
Secrets into production.

- **The backup is a secret.** The README's backup command writes the
  controller's private keys to a file. That file opens every `SealedSecret`
  for that controller, so it needs the same protection as the secrets it
  guards: encrypted at rest, access logged, and kept out of Git.
- **Keys renew, and the backup goes stale.** The README gives the default
  key renewal as 30 days. The period is set with `--key-renew-period`, and a
  value of 0 turns renewal off. The backup must be taken again after each
  renewal. An older backup restores an older key.

The lab did not run a renewal, so the 30-day default is the README's claim,
not something the transcript shows.

#### What Sealed Secrets does not give

Sealed Secrets gives you encrypted values in Git, and a controller that turns
them into Secrets inside the cluster. It does not give you the rest of a
secret-management system.

- **No central audit.** Step 13 sealed with only the public certificate, so
  the cluster sees nothing when a value is sealed. The lab set up no audit
  trail for it.
- **No rotation of the value.** Re-sealing a new password and applying it
  replaces the Secret. Nothing rotates the value at the database, and nothing
  reminds you to.
- **No safety if the controller key is lost.** Step 18 is the proof. Without
  the backup, every sealed value stays locked.

[11.05](05-secrets-at-scale.md) compares this model with external secret
stores, where the value lives in a system built for audit and rotation, and
the cluster holds only a reference. Read it before you pick between the two.

### Part 3: Vault, the store the next patterns read

Steps 20 to 22 set up Vault, and Parts 4 and 5 both read from it.

The Vault install is the one in [11.05, section 1](05-secrets-at-scale.md).
It uses the same chart, the same image digest and the same dev-mode flags, so
this chapter does not explain dev mode again. Dev mode is for the lab only,
and 11.05 says why.

The Vault namespace is at `restricted`. The chart values set the fields the
baseline asks for:

- `runAsNonRoot`, `runAsUser` and `runAsGroup` stop the container from running
  as root and fix its numeric identity. `seccompProfile: RuntimeDefault` applies
  the runtime's default filter for system calls.
- `allowPrivilegeEscalation: false` stops a process from gaining more rights
  than its parent. `readOnlyRootFilesystem: true` makes the image's own files
  read-only, and `drop: ["ALL"]` removes every Linux capability.

`injector.enabled=false` turns off the agent injector, which this chapter does
not use.

```bash
$ helm install vault charts/vault-0.34.1.tgz -n p11-11-vault --wait --timeout 300s \
  --set server.dev.enabled=true --set server.dev.devRootToken=root --set injector.enabled=false \
  --set server.image.tag='2.0.4@sha256:5be49781ecf78bfe775c5309c6a4d9f4e9e040b6c885c99eb2b12fb69855e1a2' \
  --set-json 'server.statefulSet.securityContext.pod={"runAsNonRoot":true,"runAsUser":100,"runAsGroup":1000,"fsGroup":1000,"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'server.statefulSet.securityContext.container={"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' | head -2
kubectl -n p11-11-vault wait --for=condition=Ready pod/vault-0 --timeout=240s
```

<!-- gate: output -->
```text
NAME: vault
LAST DEPLOYED: Thu Dec 10 23:26:07 2026
pod/vault-0 condition met
```

Step 21 enables the Kubernetes auth method and points it at the API server. It
then writes two policies. `bookstore-eso` reads the Bookstore database secret
and writes the pushed secret that step 25 uses. `bookstore-csi` reads only the
database secret. Each role names the ServiceAccount and namespaces that may log
in with it:

- `eso` binds `eso-vault` in `p11-11-eso-app`, with `audience=vault`.
- `csi` binds `catalog` in `p11-11-csi-file` and `p11-11-csi-sync`.

The last command reads the password from the `SENT` variable, so the value is
not in the command text.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable kubernetes
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root sh -c 'vault write auth/kubernetes/config kubernetes_host="https://$KUBERNETES_PORT_443_TCP_ADDR:443"' | head -1
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-eso - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
path "secret/data/bookstore/pushed" { capabilities = ["create", "read", "update"] }
path "secret/metadata/bookstore/pushed" { capabilities = ["create", "read", "update"] }
EOF
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-csi - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
EOF
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/kubernetes/role/eso \
  bound_service_account_names=eso-vault bound_service_account_namespaces=p11-11-eso-app policies=bookstore-eso audience=vault ttl=15m | head -1
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/kubernetes/role/csi \
  bound_service_account_names=catalog bound_service_account_namespaces=p11-11-csi-file,p11-11-csi-sync policies=bookstore-csi ttl=15m | head -1
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/db POSTGRES_USER=bookstore POSTGRES_PASSWORD="$SENT" POSTGRES_DB=bookstore | grep -E '^(path|version)'
```

<!-- gate: output -->
```text
Success! Enabled kubernetes auth method at: kubernetes/
Success! Data written to: auth/kubernetes/config
Success! Uploaded policy: bookstore-eso
Success! Uploaded policy: bookstore-csi
Success! Data written to: auth/kubernetes/role/eso
WARNING! The following warnings were returned from Vault:

  * Role csi does not have an audience configured. While audiences are not
  required, consider specifying one if your use case would benefit from
  additional JWT claim verification.

version            1
```

The `csi` role has no audience, and Vault warns about it. Vault says audiences
are not required, so the warning is a hint about extra claim checks, not a
failure. The lab keeps `csi` as it is. The ESO provider page says that from
Vault 1.21 the role must include an audience, so `eso` sets one.

Step 22 applies a default-deny ingress policy to `p11-11-vault`, then one
allow for the Vault Pod. Until a policy allows a source, Vault accepts no
ingress from it. The allow admits the two namespaces that read from Vault:
`p11-11-eso`, where the ESO controller runs, and `p11-11-csi`, where the CSI
provider runs. Both are limited to TCP port 8200.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p11-11-vault
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-readers-to-vault
  namespace: p11-11-vault
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: vault
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-11-eso
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-11-csi
      ports:
        - protocol: TCP
          port: 8200
```

```bash
$ kubectl apply -f vault-netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny-ingress created
networkpolicy.networking.k8s.io/allow-readers-to-vault created
```

The lab applies no default-deny to the operator namespaces. The API server
calls operator webhooks and proxies traffic to them, so a default-deny there
would block that traffic until its allows are written. The lab applies it to
Vault and to the consumer namespaces only. The full allow set for operators
is in [15.05][c15-05].

### Part 4: External Secrets Operator, a generator and a PushSecret

External Secrets Operator (ESO) reads Vault as its own ServiceAccount and writes
the result into a Kubernetes Secret. The reasons for installing it this way are
in [11.05, section 2](05-secrets-at-scale.md). This part uses the same chart
version, 2.12.0, with its RBAC scoped to one namespace.

Step 23 installs the chart with `scopedRBAC=true` and
`scopedNamespace=p11-11-eso-app`. The controller, the webhook and the cert
controller each take an image tag, and all three are set to the one release
digest.

```bash
$ helm install external-secrets charts/external-secrets-2.12.0.tgz -n p11-11-eso --set installCRDs=true \
  --set scopedRBAC=true --set scopedNamespace=p11-11-eso-app \
  --set image.tag='v2.12.0@sha256:7a3c4f7e038fa0f86a3172da19b9388f3f4d846e87e9994ee3474c5b72a9330d' --set webhook.image.tag='v2.12.0@sha256:7a3c4f7e038fa0f86a3172da19b9388f3f4d846e87e9994ee3474c5b72a9330d' --set certController.image.tag='v2.12.0@sha256:7a3c4f7e038fa0f86a3172da19b9388f3f4d846e87e9994ee3474c5b72a9330d' \
  --wait --timeout 300s | head -2
```

<!-- gate: output -->
```text
NAME: external-secrets
LAST DEPLOYED: Thu Dec 10 23:26:17 2026
external-secrets-cert-controller 1/1 Running
external-secrets 1/1 Running
external-secrets-webhook 1/1 Running
```

Step 24 creates the `vault` SecretStore and an ExternalSecret. The
SecretStore's `serviceAccountRef` asks for a token for `eso-vault` with the
`vault` audience, which the `eso` role checks. The ExternalSecret uses
`dataFrom` with `extract`, so every key under `bookstore/db` becomes a key of
the Secret `bookstore-db`. `creationPolicy: Owner` makes ESO the owner of that
Secret.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: eso-vault
  namespace: p11-11-eso-app
automountServiceAccountToken: false
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata:
  name: vault
  namespace: p11-11-eso-app
spec:
  provider:
    vault:
      server: http://vault.p11-11-vault.svc:8200
      path: secret
      version: v2
      auth:
        kubernetes:
          mountPath: kubernetes
          role: eso
          serviceAccountRef:
            name: eso-vault
            audiences:
              - vault
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bookstore-db
  namespace: p11-11-eso-app
spec:
  refreshInterval: 15s
  secretStoreRef:
    name: vault
    kind: SecretStore
  target:
    name: bookstore-db
    creationPolicy: Owner
  dataFrom:
    - extract:
        key: bookstore/db
```

```bash
$ for i in 1 2 3 4 5 6; do kubectl apply -f eso.yaml && break; sleep 10; done
kubectl -n p11-11-eso-app wait --for=condition=Ready secretstore/vault externalsecret/bookstore-db --timeout=120s
kubectl -n p11-11-eso-app get secretstore,externalsecret
```

<!-- gate: output -->
```text
serviceaccount/eso-vault created
secretstore.external-secrets.io/vault created
externalsecret.external-secrets.io/bookstore-db created
secretstore.external-secrets.io/vault condition met
externalsecret.external-secrets.io/bookstore-db condition met
NAME                                    AGE   STATUS   CAPABILITIES   READY
secretstore.external-secrets.io/vault   2s    Valid    ReadWrite      True

NAME                                              STORETYPE     STORE   REFRESH INTERVAL   STATUS         READY   LAST SYNC
externalsecret.external-secrets.io/bookstore-db   SecretStore   vault   15s                SecretSynced   True    0s
```

The Pod reads the synced Secret as a file, through a Secret volume. It is the
Step 8 Pod with `namespace: p11-11-eso-app`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p11-11-eso-app
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: p11-11-eso-app
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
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
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: db
      secret:
        secretName: bookstore-db
```

```bash
$ kubectl apply -f catalog-eso.yaml && kubectl -n p11-11-eso-app wait --for=condition=Ready pod/catalog --timeout=120s
kubectl -n p11-11-eso-app exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD
```

<!-- gate: output -->
```text
serviceaccount/catalog created
pod/catalog created
pod/catalog condition met
lab-sentinel-7f3a91
```

Step 25 adds a generator. The `Password` generator makes a value inside the
cluster. Its default length is 24, so `length: 32` sets it, with 4 digits, no
symbols and repeats allowed. An ExternalSecret turns that value into a Secret
with a `password` key. A PushSecret then writes the value to Vault at
`bookstore/pushed`, property `session-key`. The transcript counts 32
characters on each side.

`updatePolicy: Replace` overwrites the Vault value when it changes.
`deletionPolicy: Delete` removes the Vault value when the PushSecret is
deleted.

```yaml
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  length: 32
  digits: 4
  symbols: 0
  noUpper: false
  allowRepeat: true
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  refreshInterval: 1h
  target:
    name: bookstore-session
  dataFrom:
    - sourceRef:
        generatorRef:
          apiVersion: generators.external-secrets.io/v1alpha1
          kind: Password
          name: bookstore-session
---
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata:
  name: bookstore-session
  namespace: p11-11-eso-app
spec:
  refreshInterval: 1h
  updatePolicy: Replace
  deletionPolicy: Delete
  secretStoreRefs:
    - name: vault
      kind: SecretStore
  selector:
    secret:
      name: bookstore-session
  data:
    - match:
        secretKey: password
        remoteRef:
          remoteKey: bookstore/pushed
          property: session-key
```

```bash
$ kubectl apply -f eso-push.yaml
kubectl -n p11-11-eso-app wait --for=condition=Ready externalsecret/bookstore-session pushsecret/bookstore-session --timeout=120s
kubectl -n p11-11-eso-app get secret bookstore-session -o jsonpath='{.data.password}' | base64 -d | wc -c | tr -d ' '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get -field=session-key secret/bookstore/pushed | wc -c | tr -d ' '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv metadata get secret/bookstore/pushed | grep -E '^current_version'
```

<!-- gate: output -->
```text
password.generators.external-secrets.io/bookstore-session created
externalsecret.external-secrets.io/bookstore-session created
pushsecret.external-secrets.io/bookstore-session created
externalsecret.external-secrets.io/bookstore-session condition met
pushsecret.external-secrets.io/bookstore-session condition met
32
32
current_version         1
```

Step 25b is a deliberate failure. Deleting the PushSecret with
`deletionPolicy: Delete` means ESO must delete the value in Vault first. The
`bookstore-eso` policy from step 21 has no `delete` capability. Vault answers
with a 403 on the DELETE, so the PushSecret stays, with a deletion timestamp
and status `Errored`.

```bash
$ kubectl -n p11-11-eso-app delete pushsecret bookstore-session --wait=false
sleep 20
kubectl -n p11-11-eso-app get pushsecret bookstore-session --no-headers | awk '{print $1, $NF}'
[ -n "$(kubectl -n p11-11-eso-app get pushsecret bookstore-session -o jsonpath='{.metadata.deletionTimestamp}')" ] && echo 'deletionTimestamp is set, the object is still there'
kubectl -n p11-11-eso-app get pushsecret bookstore-session -o jsonpath='{.status.conditions[*].reason}{"\n"}{.status.conditions[*].message}{"\n"}' 2>&1 | cut -c1-240
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get -field=session-key secret/bookstore/pushed | wc -c | tr -d ' '
```

<!-- gate: output -->
```text
pushsecret.external-secrets.io "bookstore-session" deleted from p11-11-eso-app namespace
bookstore-session 21s
deletionTimestamp is set, the object is still there
Errored
Failed to Delete Secrets from Provider: could not delete secret bookstore/pushed: Error making API request.

URL: DELETE http://vault.p11-11-vault.svc:8200/v1/secret/data/bookstore/pushed
Code: 403. Errors:

* 1 error occurred:
    * permission denied


32
```

Step 25c fixes the policy, not the PushSecret. It adds `delete` to the data and
metadata paths. The PushSecret then finishes, and Vault has no value at the
path.

```bash
$ kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write bookstore-eso - <<'EOF'
path "secret/data/bookstore/db" { capabilities = ["read"] }
path "secret/data/bookstore/pushed" { capabilities = ["create", "read", "update", "delete"] }
path "secret/metadata/bookstore/pushed" { capabilities = ["create", "read", "update", "delete"] }
EOF
kubectl -n p11-11-eso-app wait --for=delete pushsecret/bookstore-session --timeout=150s
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv get secret/bookstore/pushed 2>&1 | grep -E 'No value|deletion_time|version|Code' | head -3
```

<!-- gate: output -->
```text
Success! Uploaded policy: bookstore-eso
pushsecret.external-secrets.io/bookstore-session condition met
No value found at secret/data/bookstore/pushed
```

### Part 5: the Secrets Store CSI driver

The CSI driver mounts the secret into the Pod as a volume, and the Vault
provider fetches it. This is the one place in this chapter that uses a
privileged namespace. The node plugin mounts host paths, and both `restricted`
and `baseline` forbid `hostPath`. The consumer namespaces stay at
`restricted`. The `csi` volume type is allowed under `restricted`, so the
Pods need no exception. The [Pod Security Standards][pss] list the allowed
volume types, and the [baseline][pss-baseline] section covers `hostPath`.

Step 26 creates the namespace at `privileged` for enforce, with `audit` and
`warn` at `restricted`. The guide records this exception in its namespace
exceptions registry, `security/namespace-exceptions.yaml`, with a reason, this
chapter and an expiry.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-11-csi
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
```

```bash
$ kubectl apply -f csi-ns.yaml
kubectl get ns p11-11-csi -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/warn
```

<!-- gate: output -->
```text
namespace/p11-11-csi created
NAME         STATUS   AGE   ENFORCE      WARN
p11-11-csi   Active   0s    privileged   restricted
```

Step 27 installs the driver, chart 1.6.2, with sync and rotation on. The four
images are pinned by digest: the driver, its CRDs, the node-driver-registrar
and the liveness probe. `syncSecret.enabled=true` lets the driver create a
Kubernetes Secret. `enableSecretRotation=true` with `rotationPollInterval=15s`
has the driver check for new values every 15 seconds. Rotation updates the
mounted file and the synced Secret. It does not update environment variables,
so a Pod that reads one must restart. Rotation is an alpha feature and off by
default ([auto-rotation][csi-rotation]).

```bash
$ helm install csi-driver charts/secrets-store-csi-driver-1.6.2.tgz -n p11-11-csi \
  --set linux.image.tag='v1.6.2@sha256:939ef17f3840e0902fe5d6d16574bdc2e70636994ca0107f52bb3b9bc67df081' --set linux.crds.image.tag='v1.6.2@sha256:e3fc331a603b4e14a6acc8e897c78b6170c4ca40e1759f58fc122e5df71c89e5' \
  --set linux.registrarImage.tag='v2.16.0@sha256:ab482308a4921e28a6df09a16ab99a457e9af9641ff44fb1be1a690d07ce8b70' --set linux.livenessProbeImage.tag='v2.18.0@sha256:c4cc074199c045dd73ab85f28897e2a32f4d6f38ffdba4f3b13b8007ccbd3570' \
  --set syncSecret.enabled=true --set enableSecretRotation=true --set rotationPollInterval=15s \
  --wait --timeout 300s | head -2
```

<!-- gate: output -->
```text
I1210 23:27:23.924041   18822 warnings.go:107] "Warning: would violate PodSecurity \"restricted:v1.37\": allowPrivilegeEscalation != false (container \"crds-upgrade\" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (container \"crds-upgrade\" must set securityContext.capabilities.drop=[\"ALL\"]), runAsNonRoot != true (pod or container \"crds-upgrade\" must set securityContext.runAsNonRoot=true), seccompProfile (pod or container \"crds-upgrade\" must set securityContext.seccompProfile.type to \"RuntimeDefault\" or \"Localhost\")"
I1210 23:27:28.648780   18822 warnings.go:107] "Warning: would violate PodSecurity \"restricted:v1.37\": privileged (container \"secrets-store\" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (containers \"node-driver-registrar\", \"secrets-store\", \"liveness-probe\" must set securityContext.allowPrivilegeEscalation=false), unrestricted capabilities (containers \"node-driver-registrar\", \"secrets-store\", \"liveness-probe\" must set securityContext.capabilities.drop=[\"ALL\"]), restricted volume types (volumes \"mountpoint-dir\", \"registration-dir\", \"plugin-dir\", \"providers-dir\", \"providers-dir-0\" use restricted volume type \"hostPath\"), runAsNonRoot != true (pod or containers \"node-driver-registrar\", \"secrets-store\", \"liveness-probe\" must set securityContext.runAsNonRoot=true), seccompProfile (pod or containers \"node-driver-registrar\", \"secrets-store\", \"liveness-probe\" must set securityContext.seccompProfile.type to \"RuntimeDefault\" or \"Localhost\")"
NAME: csi-driver
LAST DEPLOYED: Thu Dec 10 23:27:23 2026
```

The helm install prints PodSecurity warnings for the driver's own Pods. The
node plugin's `secrets-store` container is `privileged`, and its volumes are
`hostPath`. Those two findings force the exception. The same warnings also
list a missing `allowPrivilegeEscalation`, `capabilities`, `runAsNonRoot` and
`seccompProfile` on the driver containers and the `crds-upgrade` job. Chart
1.6.2 exposes no `securityContext` values, so none of those can be set. That is
why this namespace is the only one outside `restricted`.

The Vault provider comes from chart 0.34.1. It turns off the Vault server and
the auth delegator, and enables the CSI provider. The Vault Agent in the
provider pod uses the same 2.0.4 digest as step 20. The provider pod runs with
seccomp `RuntimeDefault`, a read-only root filesystem, no privilege escalation,
and all capabilities dropped. The provider image sets no user, so it runs as
root, and the lab sets no `runAsNonRoot` for it. The first warning below says
so.

```bash
$ helm install vault-csi charts/vault-0.34.1.tgz -n p11-11-csi \
  --set server.enabled=false --set server.authDelegator.enabled=false --set injector.enabled=false \
  --set csi.enabled=true --set global.externalVaultAddr=http://vault.p11-11-vault.svc:8200 \
  --set csi.image.tag='1.7.4@sha256:6510bbc21b3e39e3f201b726b60bd25ed06fddfb7c6bc044ffff17c5e9958d3c' --set csi.agent.image.tag='2.0.4@sha256:5be49781ecf78bfe775c5309c6a4d9f4e9e040b6c885c99eb2b12fb69855e1a2' \
  --set-json 'csi.daemonSet.securityContext.pod={"seccompProfile":{"type":"RuntimeDefault"}}' \
  --set-json 'csi.daemonSet.securityContext.container={"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}' \
  --wait --timeout 300s | head -2
kubectl -n p11-11-csi rollout status daemonset/csi-driver-secrets-store-csi-driver --timeout=180s
kubectl -n p11-11-csi rollout status daemonset/vault-csi-csi-provider --timeout=180s
```

<!-- gate: output -->
```text
I1210 23:27:28.840581   19111 warnings.go:107] "Warning: would violate PodSecurity \"restricted:v1.37\": restricted volume types (volume \"providervol\" uses restricted volume type \"hostPath\"), runAsNonRoot != true (pod or container \"vault-csi-provider\" must set securityContext.runAsNonRoot=true)"
NAME: vault-csi
LAST DEPLOYED: Thu Dec 10 23:27:28 2026
Waiting for daemon set "csi-driver-secrets-store-csi-driver" rollout to finish: 0 of 1 updated pods are available...
daemon set "csi-driver-secrets-store-csi-driver" successfully rolled out
Waiting for daemon set "vault-csi-csi-provider" rollout to finish: 0 of 1 updated pods are available...
daemon set "vault-csi-csi-provider" successfully rolled out
csi-driver-secrets-store-csi 3/3 Running
vault-csi-csi 2/2 Running
```

Step 28 mounts the secret as a file. The SecretProviderClass is `v1`. It names
the `vault` provider, the Vault role `csi`, the Vault address and the object
to fetch. The provider logs in to Vault as the Pod's own ServiceAccount,
`catalog`, which the `csi` role binds. The file appears in the Pod, and the
namespace holds no Secret objects.

```yaml
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: vault-bookstore-db
  namespace: p11-11-csi-file
spec:
  provider: vault
  parameters:
    roleName: csi
    vaultAddress: http://vault.p11-11-vault.svc:8200
    objects: |
      - objectName: POSTGRES_PASSWORD
        secretPath: secret/data/bookstore/db
        secretKey: POSTGRES_PASSWORD
```

The Pod is the Step 8 Pod with a `csi` volume in place of the Secret volume.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p11-11-csi-file
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: p11-11-csi-file
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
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
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: db
      csi:
        driver: secrets-store.csi.k8s.io
        readOnly: true
        volumeAttributes:
          secretProviderClass: vault-bookstore-db
```

```bash
$ kubectl apply -f csi-file.yaml -f catalog-csi-file.yaml
kubectl -n p11-11-csi-file wait --for=condition=Ready pod/catalog --timeout=180s
kubectl -n p11-11-csi-file exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD; echo
kubectl -n p11-11-csi-file get secret -o name 2>/dev/null | wc -l | tr -d ' '
```

<!-- gate: output -->
```text
secretproviderclass.secrets-store.csi.x-k8s.io/vault-bookstore-db created
serviceaccount/catalog created
pod/catalog created
pod/catalog condition met
lab-sentinel-7f3a91
0
```

Step 29 adds `secretObjects`. The driver mirrors the file into a Kubernetes
Secret named `bookstore-db`. The sync only happens once a Pod mounts the
volume, so the first read returns NotFound. The [sync page][csi-sync] says the
Secret is deleted again when the last Pod that consumes it goes.

```yaml
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: vault-bookstore-db
  namespace: p11-11-csi-sync
spec:
  provider: vault
  parameters:
    roleName: csi
    vaultAddress: http://vault.p11-11-vault.svc:8200
    objects: |
      - objectName: POSTGRES_PASSWORD
        secretPath: secret/data/bookstore/db
        secretKey: POSTGRES_PASSWORD
  secretObjects:
    - secretName: bookstore-db
      type: Opaque
      data:
        - objectName: POSTGRES_PASSWORD
          key: POSTGRES_PASSWORD
```

The sync variant of the Pod mounts the same volume and also reads the synced
Secret as an environment variable, `POSTGRES_PASSWORD_AT_START`. Step 32 uses
it to show that the variable goes stale. The volume must mount first, because
that is what creates the Secret.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: catalog
  namespace: p11-11-csi-sync
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: catalog
  namespace: p11-11-csi-sync
  labels:
    app.kubernetes.io/name: catalog
spec:
  serviceAccountName: catalog
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: docker.io/library/busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # busybox 1.36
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
      env:
        - name: POSTGRES_PASSWORD_AT_START
          valueFrom:
            secretKeyRef:
              name: bookstore-db
              key: POSTGRES_PASSWORD
      volumeMounts:
        - name: tmp
          mountPath: /tmp
        - name: db
          mountPath: /run/secrets/db
          readOnly: true
  volumes:
    - name: tmp
      emptyDir: {}
    - name: db
      csi:
        driver: secrets-store.csi.k8s.io
        readOnly: true
        volumeAttributes:
          secretProviderClass: vault-bookstore-db
```

```bash
$ kubectl apply -f csi-sync.yaml
kubectl -n p11-11-csi-sync get secret bookstore-db 2>&1 | head -2
kubectl apply -f catalog-csi-sync.yaml
kubectl -n p11-11-csi-sync wait --for=condition=Ready pod/catalog --timeout=180s
kubectl -n p11-11-csi-sync get secret bookstore-db
kubectl -n p11-11-csi-sync exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD; echo
```

<!-- gate: output -->
```text
secretproviderclass.secrets-store.csi.x-k8s.io/vault-bookstore-db created
Error from server (NotFound): secrets "bookstore-db" not found
serviceaccount/catalog created
pod/catalog created
pod/catalog condition met
NAME           TYPE     DATA   AGE
bookstore-db   Opaque   1      0s
lab-sentinel-7f3a91
```

### Part 6: which pattern leaves material in etcd

This Part reports what `labs/11-11.sh` did in Steps 30 to 32. Its `etcd_row`
and `until_ok` helpers and its `NEWPW` and `t0` variables are the script's,
so the blocks are not meant to be typed.

Most patterns in this chapter end in a Kubernetes Secret that the API server
stores. Sealed Secrets also stores the SealedSecret, which holds ciphertext,
and the file-only CSI mount stores no Secret at all. What each leaves in etcd
is the question this part answers. The Kubernetes guide to encrypting data at
rest says:

> By default, the API server stores plain-text representations of resources
> into etcd, with no at-rest encryption.

Source: [Encrypting confidential data at rest][encrypt-data].

The lab's kind cluster has no encryption at rest, so every Secret object the
patterns create is plain text in etcd. The question is which patterns create
one, how many copies they leave, and how long a copy stays.

The lab reads etcd directly from the control-plane etcd Pod, with `etcdctl`
and the certificates under `/etc/kubernetes/pki/etcd`. [05.04, section
4][c05-04-s4] shows the same attack by hand from inside the node. Here a
helper, `etcd_row`, reads one key prefix per pattern. It prints how many keys
sit under the prefix and how many lines of the stored value hold the password,
so the difference between patterns is counted and not eyeballed. Step 30 reads
all six.

```bash
$ etcd_row 'SOPS: Secret' /registry/secrets/p11-11-sops/
etcd_row 'Sealed: SealedSecret' /registry/bitnami.com/sealedsecrets/p11-11-sealed/
etcd_row 'Sealed: Secret' /registry/secrets/p11-11-sealed/
etcd_row 'ESO: Secret' /registry/secrets/p11-11-eso-app/
etcd_row 'CSI, file only: Secret' /registry/secrets/p11-11-csi-file/
etcd_row 'CSI, synced: Secret' /registry/secrets/p11-11-csi-sync/
```

<!-- gate: output -->
```text
SOPS: Secret                 keys=1  lines-holding-the-password=2
Sealed: SealedSecret         keys=1  lines-holding-the-password=0
Sealed: Secret               keys=1  lines-holding-the-password=1
ESO: Secret                  keys=2  lines-holding-the-password=1
CSI, file only: Secret       keys=0  lines-holding-the-password=0
CSI, synced: Secret          keys=1  lines-holding-the-password=1
```

Read the output as the copies each pattern leaves behind. The SealedSecret
holds no password line at all, because it is encrypted for the controller's
key. The Secret that the controller makes from it holds one. The ESO row has
two keys, one of them the generated Secret, and one line that holds the
password. The file-only CSI row has no Secret object, so nothing is left in
etcd. The synced CSI row leaves one, for as long as a Pod mounts it.

The SOPS row shows two lines, and one of them is not the value at all. Step
30b checks where the second one comes from.

#### Step 30b: the SOPS count with server-side apply

The SOPS Secret was applied with `kubectl apply` in client-side mode. That mode
writes a copy of the whole object into the `last-applied-configuration`
annotation, so the value appears a second time. Deleting the Secret and
applying it again with `--server-side` removes that copy.

```bash
$ kubectl -n p11-11-sops delete secret bookstore-db
(cd sops && kustomize build --enable-alpha-plugins --enable-exec . | kubectl apply --server-side -f -)
etcd_row 'SOPS, server-side apply' /registry/secrets/p11-11-sops/
```

<!-- gate: output -->
```text
secret "bookstore-db" deleted from p11-11-sops namespace
secret/bookstore-db serverside-applied
SOPS, server-side apply      keys=1  lines-holding-the-password=1
```

After the change the SOPS value is one line in etcd. The second copy was the
annotation, and server-side apply does not write one.

#### Step 31: a synced CSI Secret leaves with its last Pod

The CSI driver makes the Kubernetes Secret only when a Pod mounts the volume,
and it removes the Secret when no Pod mounts it. The docs say so in these
words: "When all the pods consuming the secret are deleted, the Kubernetes
secret is also deleted" (see [Sync as Kubernetes Secret][csi-sync]).
Step 31 deletes the one Pod that mounts it, then reads etcd.

```bash
$ kubectl -n p11-11-csi-sync delete pod catalog --wait=true --timeout=90s
until_ok 60 "! kubectl -n p11-11-csi-sync get secret bookstore-db"
kubectl -n p11-11-csi-sync get secret bookstore-db 2>&1 | head -2
etcd_row 'CSI, synced: Secret' /registry/secrets/p11-11-csi-sync/
```

<!-- gate: output -->
```text
pod "catalog" deleted from p11-11-csi-sync namespace
Error from server (NotFound): secrets "bookstore-db" not found
CSI, synced: Secret          keys=0  lines-holding-the-password=0
```

`until_ok` is the lab's helper that waits for a command to succeed, with a
time limit. Here it waits for the Secret to disappear. The count is zero
afterwards, so the synced copy exists only while a Pod uses it.

Step 32 needs that Pod again. Apply it and wait until it is Ready. The script
does the same here and prints nothing for it:

```bash
$ kubectl apply -f catalog-csi-sync.yaml
kubectl -n p11-11-csi-sync wait --for=condition=Ready pod/catalog --timeout=180s
```

#### Step 32: rotation, and what reaches the Pod

The value is rotated in Vault, then each consumer is timed from that change.
The three consumers are the ESO Secret, the file in the Pod that mounts the
ESO Secret, and the CSI file in its own namespace. The ESO Secret is set to
refresh every 15 s. The CSI driver was installed with sync and rotation on,
and its poll is 15 s.

Rotation in the CSI driver is an alpha feature and is off by default. The
lab turns it on, so the numbers below depend on that setting. The docs also
say that the file is updated on the kubelet's next republish call after the
poll interval, so the timing belongs to the kubelet as well as the driver
(see [Secret auto-rotation][csi-rotation]).

```bash
$ t0=$(date +%s)
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/db POSTGRES_USER=bookstore POSTGRES_PASSWORD="$NEWPW" POSTGRES_DB=bookstore | grep -E '^version'
(until_ok 300 "kubectl -n p11-11-eso-app get secret bookstore-db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d | grep -q $NEWPW" && echo "ESO: the synced Secret changed within $(( $(date +%s) - t0 )) seconds (refreshInterval 15s)") &
(until_ok 300 "kubectl -n p11-11-eso-app exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD | grep -q $NEWPW" && echo "ESO: the file in the Pod that mounts that Secret changed within $(( $(date +%s) - t0 )) seconds") &
(until_ok 300 "kubectl -n p11-11-csi-sync exec catalog -- cat /run/secrets/db/POSTGRES_PASSWORD | grep -q $NEWPW" && echo "CSI: the mounted file changed within $(( $(date +%s) - t0 )) seconds (rotationPollInterval 15s)") &
wait
echo "CSI Secret now: $(kubectl -n p11-11-csi-sync get secret bookstore-db -o jsonpath='{.data.POSTGRES_PASSWORD}' | base64 -d)"
echo "CSI Pod env, read at its start: $(kubectl -n p11-11-csi-sync exec catalog -- sh -c 'echo $POSTGRES_PASSWORD_AT_START')"
```

`NEWPW` holds the new value. The three waits run in parallel, so each line
reports its own time from `t0`. The variable `POSTGRES_PASSWORD_AT_START` is
the env entry of the sync Pod from Step 29, set when the Pod last started.

<!-- gate: output -->
```text
version            2
ESO: the synced Secret changed within 8 seconds (refreshInterval 15s)
ESO: the file in the Pod that mounts that Secret changed within 45 seconds
CSI: the mounted file changed within 86 seconds (rotationPollInterval 15s)
CSI Secret now: lab-sentinel-rotated-2c4d
CSI Pod env, read at its start: lab-sentinel-7f3a91
```

These are the timings from one run, not a benchmark. The ESO Secret changed
in 8 seconds, inside the 15-second refresh interval. The file in the Pod that
mounts it took 45 seconds. The CSI file took 86 seconds. The docs say the
update waits for the kubelet's republish call after the poll interval, so the
15-second poll does not set the time alone. Other runs may differ.

The CSI Pod's environment variable kept the old value. The CSI docs say why:
"The pod needs to be restarted to get the latest secret as environment
variable". Rotation updates the mounted file and the synced Secret. It does not
restart a Pod or change its environment. An application that reads its
password from an environment variable must be restarted, or must read the
file instead. The docs name a tool such as Reloader for that
([auto-rotation][csi-rotation]).

SOPS and Sealed Secrets were not timed. A new value means re-encrypting the
file or sealing the Secret again, committing it, and applying it. Neither
pattern reads a store, so the lab has no refresh to time. The matrix below
says "by commit" for both.

### The decision matrix and its written result

The matrix is built from the lab's numbers above, and the failures are the
ones the lab recorded. "Measured" means the value came from Steps 30 to 32.
"By commit" means the lab has no refresh for the pattern, and a new value goes
in through Git. A cell that says "Not measured" is a gap, not a zero. The
first table covers where the value sits.

| Pattern | Git holds | Cleartext exists in | Opened with |
|---|---|---|---|
| SOPS + KSOPS | Encrypted values | CI memory, then etcd | An age key in CI |
| Sealed Secrets | A SealedSecret | Controller, then etcd | Controller key |
| ESO with Vault | A reference | Vault, the Secret, the Pod | Vault role `eso` |
| CSI, file only | A reference | Vault, the mounted file | Vault role `csi` |
| CSI, with sync | A reference | Vault, file, Secret | Vault role `csi` |

The second covers what the lab measured. The etcd column is Steps 30 to 31.

| Pattern | Left in etcd | Rotation reaches the Pod |
|---|---|---|
| SOPS + KSOPS | 1 key; 2 lines, 1 with SSA | By commit |
| Sealed Secrets | SealedSecret 0 lines; Secret 1 | By commit |
| ESO with Vault | 2 keys, 1 line | Secret 8 s, file 45 s |
| CSI, file only | 0 keys | Not timed alone |
| CSI, with sync | 1 key, 1 line; 0 after Pod | File 86 s; env var stale |

"SSA" is server-side apply (Step 30b). The Secret column for ESO counts the
generated Secret as the second key. The third table covers what each pattern
costs when something goes wrong.

| Pattern | A lost key | Audit | Extra privilege |
|---|---|---|---|
| SOPS + KSOPS | No build (step 7) | Git history | None in the cluster |
| Sealed Secrets | Old files stay locked (18) | None seen | None |
| ESO with Vault | Not measured | Vault audit device | Vault role, policies |
| CSI, file only | Not measured | Vault audit device | Privileged namespace |
| CSI, with sync | Not measured | Vault audit device | Privileged namespace |

The failure each pattern showed in the lab. SOPS: client-side apply wrote
the value into the last-applied annotation (Step 30b). Sealed Secrets: a
renamed copy did not unseal (Step 15), and a new controller key left the old
SealedSecret locked until the backup was restored (Steps 18 and 19). ESO:
deleting the PushSecret could not finish while the Vault policy denied
`delete` (Step 25b). CSI: the environment variable kept the old value after a
rotation (Step 32), and the driver namespace has to be privileged (Step 26).

"Vault audit device" means a place to look, not something the lab ran. Vault
has audit devices, and they are off until someone enables them ([Vault audit
devices][vault-audit]). The lab enabled none. SOPS has no audit of its own in
the cluster, so its trail is Git history for the encrypted file, which the lab
did not inspect either.

The lost-key cells for the two Git-first patterns are the expensive ones. A
SealedSecret is only as good as the controller's key, and the lab shows it
directly: a new controller makes a new key, and the old SealedSecret does not
unseal until the backup is restored. A SOPS file is only as good as its
recipients' keys, so the team needs a second recipient with a key it can still
reach. The lab did not test the cost of a lost key for ESO or CSI, because a
store holds those values, and the lab did not lose the store.

The written result follows from the tables. Choose by what must hold when
something goes wrong, not by the tool you like best.

Use the CSI file-only form when no Secret object may exist in the cluster and
the application reads its secret from a file. The lab shows zero keys in etcd
for it. The price is the privileged driver namespace, and its rotation was not
timed on its own, so time it before relying on a number.

Use ESO with a store when rotation and audit matter. The value lives in Vault,
the file in a Pod that mounts the Secret changed 45 seconds after the value
changed in Vault in this run, and Vault can record each read once an audit
device is on.
The cost is a Secret in etcd while the application runs.

Use Sealed Secrets when the repository is the source of truth and there is no
store. Back up the controller's key and drill the restore, because the lab
shows that a new key leaves the old SealedSecret unable to unseal.

Use SOPS when decryption belongs in CI or in the GitOps tool. Keep at least
two reachable recipients. When a recipient leaves, rotate the data key and the
values, because removing a recipient keeps the old data key. Every rotation
is a commit. With Argo CD, decrypting at render time is the style its docs
caution against, because the rendered plaintext is cached. Prefer Flux's native
SOPS decryption, or decrypt in CI.

Platforms usually combine two of these: a store for runtime secrets, and an
encrypt-and-commit path for the bootstrap values that must exist before the
store is up. The split is covered in
[15.05](../15-day-to-day-production-ops/05-production-secrets-vault-eso.md).

The lab did not measure scale, so every number here is for one cluster with
one Pod per pattern, and the rotation timings are one run. It used no cloud
secret store, only Vault. It did not run Flux or Argo CD, so the decryption
path in those tools is not measured here. Treat the matrix as the behaviour of
these patterns in this lab, not as a production guarantee.

### Part 7: Vault Transit, a key that never leaves Vault

Steps 33 to 39 use Vault's Transit secrets engine. Steps that fail on purpose
are marked as deliberate.

Transit encrypts and decrypts data for an application, and it does not store
the data. The key stays in Vault. Each ciphertext starts with the key version
that made it, so `vault:v1:` means version 1. You store the ciphertext where
the application keeps its data.

Step 33 enables Transit, creates `bookstore-db` (type `aes256-gcm96`), and
encrypts a sentinel. Transit takes base64 plaintext, and the script keeps the
base64 of the sentinel in `PT`, set just before Step 33.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault secrets enable transit
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -f transit/keys/bookstore-db >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(name|type|latest_version|min_decryption_version) '
ct1=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "ciphertext prefix: ${ct1%%:*}:$(echo "$ct1" | cut -d: -f2): length ${#ct1}"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" | base64 -d; echo
```

<!-- gate: output -->
```text
Success! Enabled the transit secrets engine at: transit/
latest_version            1
min_decryption_version    1
name                      bookstore-db
type                      aes256-gcm96
ciphertext prefix: vault:v1: length 73
lab-sentinel-7f3a91
```

Step 34 rotates the key. The new ciphertext is written under version 2, and the
old one still decrypts, because version 1 is still allowed.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -f transit/keys/bookstore-db/rotate >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(latest_version|min_decryption_version) '
ct2=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "new ciphertext prefix: $(echo "$ct2" | cut -d: -f1-2)"
echo "old ciphertext prefix: $(echo "$ct1" | cut -d: -f1-2)"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" | base64 -d; echo
```

<!-- gate: output -->
```text
latest_version            2
min_decryption_version    1
new ciphertext prefix: vault:v2
old ciphertext prefix: vault:v1
lab-sentinel-7f3a91
```

Step 35 gives a token one policy: `update` on `transit/rewrap/bookstore-db`.
Rewrap moves a ciphertext to the latest version without returning the
plaintext. The token rewraps the version 1 ciphertext to version 2.

```bash
$ kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write transit-rewrap-only - <<'EOF'
path "transit/rewrap/bookstore-db" { capabilities = ["update"] }
EOF
rw=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault token create -policy=transit-rewrap-only -ttl=10m -field=token)
ct1b=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$rw vault write -field=ciphertext transit/rewrap/bookstore-db ciphertext="$ct1")
echo "rewrapped prefix: $(echo "$ct1b" | cut -d: -f1-2)"
```

<!-- gate: output -->
```text
Success! Uploaded policy: transit-rewrap-only
rewrapped prefix: vault:v2
```

Step 36 is a deliberate failure. The same token asks to decrypt, and Vault
refuses it with a 403. The policy works as intended.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$rw vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1b" 2>&1 | grep -E 'Code|permission denied' | head -2
```

<!-- gate: output -->
```text
Code: 403. Errors:
    * permission denied
```

Step 37 sets `min_decryption_version` to 2, which retires version 1 for
decryption. The rewrapped ciphertext still decrypts.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write transit/keys/bookstore-db/config min_decryption_version=2 >/dev/null
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault read transit/keys/bookstore-db | grep -E '^(latest_version|min_decryption_version) '
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1b" | base64 -d; echo
```

<!-- gate: output -->
```text
latest_version            2
min_decryption_version    2
lab-sentinel-7f3a91
```

Step 38 is a deliberate failure. It decrypts the original ciphertext, which was
never rewrapped. Vault refuses it because version 1 is now below the minimum.
Rewrap has to come before retirement, or the old data becomes unreadable.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$ct1" 2>&1 | grep -E 'Code|ciphertext' | head -2 | cut -c1-200
```

<!-- gate: output -->
```text
Code: 400. Errors:
* ciphertext or signature version is disallowed by policy (too old)
```

#### Step 39: envelope encryption

`datakey/plaintext` returns a data key (DEK) in plaintext, and the same DEK
wrapped by the Transit key (KEK). This is Diagram B: the DEK encrypts the data,
and the KEK wraps the DEK. The lab encrypts a file with the DEK, drops the
plaintext, and unwraps the DEK through `transit/decrypt` to read the file back.

```bash
$ out=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -format=json -f transit/datakey/plaintext/bookstore-db)
export DEK=$(echo "$out" | sed -n 's/.*"plaintext": "\([^"]*\)".*/\1/p')
wrapped=$(echo "$out" | sed -n 's/.*"ciphertext": "\([^"]*\)".*/\1/p')
echo "wrapped DEK prefix: $(echo "$wrapped" | cut -d: -f1-2); DEK is $(echo "$DEK" | base64 -d | wc -c | tr -d ' ') bytes"
openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:DEK -in export.txt -out export.enc
unset DEK out
echo "data file: $(wc -c < export.enc | tr -d ' ') bytes; the DEK is gone from this shell, only the wrapped DEK is kept"
export DEK=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=plaintext transit/decrypt/bookstore-db ciphertext="$wrapped")
openssl enc -d -aes-256-cbc -pbkdf2 -pass env:DEK -in export.enc
unset DEK
```

<!-- gate: output -->
```text
wrapped DEK prefix: vault:v2; DEK is 32 bytes
data file: 48 bytes; the DEK is gone from this shell, only the wrapped DEK is kept
orders export: three rows
```

The wrapped DEK starts `vault:v2:` because Step 34 rotated the key. The lab
keeps it in the shell variable `wrapped`. In a real pipeline it sits beside
`export.enc`, in a header or a sidecar file. Without a token that can call
`transit/decrypt` on this key, a copy of `export.enc` and its wrapped DEK is
of no use.

#### Why Transit beats a key held in the app

- **The key never reaches the app.** A key in a config file or an environment
  variable can be read by anything that can read that file or variable.
- **Rewrap needs no plaintext.** A rotation job moves ciphertext to a new
  version without seeing the data.
- **A policy can allow rewrap alone.** Step 36 shows the 403. A stolen rotation
  token cannot read the data.
- **The price is a runtime dependency.** Each call goes to Vault, so Vault's
  availability and latency are on the application's path. Envelope encryption
  with a cached or wrapped data key (Step 39) reduces the calls.

The Transit docs say the engine "doesn't store the data", and that `rewrap`
uses "the latest version of the named key". Sources:
[Transit secrets engine][vault-transit] and [Transit API][vault-transit-api].

### Part 8: Vault JWT auth with the claims a GitHub Actions job presents

A CI job can log in to Vault with an OIDC token. GitHub's issuer is
`https://token.actions.githubusercontent.com`. The token carries claims such as
`sub`, `aud`, `ref`, `repository` and `job_workflow_ref`. The job gets the token
only when its workflow sets `permissions: id-token: write`. Source:
[GitHub OIDC reference][gh-oidc].

**The lab signs its own tokens. GitHub did not mint them.** The lab signs them
with a lab key and uses the claim names GitHub documents, for the repository
`example-org/bookstore`. Steps 40 to 45 show how a Vault role checks claims.
They do not show a real GitHub job logging in, which [Cited, not
run](#cited-not-run) explains.

`claims_for` and `mkjwt` are the lab's helper functions. They build the claims
and sign them with the lab's key, and the lab defines them before Step 40. The
claims are printed in Step 41.

Step 40 enables `jwt-lab`, which trusts one public key through
`jwt_validation_pubkeys`. The role `ci-deploy` is bound to one repository, one
branch and one workflow. It requires `bound_audiences`, issues 5 minute tokens,
and grants the policy `ci-read`.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable -path=jwt-lab jwt
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-lab/config jwt_validation_pubkeys="$(cat jwt.pub)" bound_issuer=https://token.actions.githubusercontent.com | head -1
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault policy write ci-read - <<'EOF'
path "secret/data/bookstore/ci" { capabilities = ["read"] }
EOF
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-lab/role/ci-deploy - <<'JSON'
{
  "role_type": "jwt",
  "user_claim": "repository",
  "bound_audiences": ["vault-lab"],
  "bound_claims": {
    "repository": "example-org/bookstore",
    "ref": "refs/heads/main",
    "job_workflow_ref": "example-org/bookstore/.github/workflows/deploy.yml@refs/heads/main"
  },
  "token_policies": ["ci-read"],
  "token_ttl": "5m",
  "token_max_ttl": "10m"
}
JSON
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault kv put secret/bookstore/ci registry_token=lab-ci-value | grep '^version'
```

<!-- gate: output -->
```text
Success! Enabled jwt auth method at: jwt-lab/
Success! Data written to: auth/jwt-lab/config
Success! Uploaded policy: ci-read
Success! Data written to: auth/jwt-lab/role/ci-deploy
version            1
```

Step 41 is the success case. A job on `main` in `example-org/bookstore` logs in
and reads `secret/bookstore/ci`. The same token gets a 403 on
`secret/bookstore/db`.

```bash
$ echo "$(claims_for example-org/bookstore refs/heads/main vault-lab)"
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main vault-lab)")
tok=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt")
echo "token issued: ${tok%%.*}.<redacted>"
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$tok vault kv get -field=registry_token secret/bookstore/ci; echo
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=$tok vault kv get secret/bookstore/db 2>&1 | grep -E 'Code|permission denied' | head -2
```

<!-- gate: output -->
```text
{"iss":"https://token.actions.githubusercontent.com","aud":"vault-lab","sub":"repo:example-org/bookstore:ref:refs/heads/main","repository":"example-org/bookstore","repository_owner":"example-org","ref":"refs/heads/main","job_workflow_ref":"example-org/bookstore/.github/workflows/deploy.yml@refs/heads/main","iat":1796945380,"nbf":1796945380,"exp":1796945680}
token issued: hvs.<redacted>
lab-ci-value
Code: 403. Errors:
    * permission denied
```

The role binds on `repository`, `ref` and `job_workflow_ref`. It does not bind
on `sub`, which the lab's token carries in GitHub's default form,
`repo:ORG/REPO:ref:refs/heads/BRANCH`.

Steps 42 and 43 are deliberate failures. Each changes one claim, and Vault
refuses the login.

```bash
$ jwt=$(mkjwt "$(claims_for example-org/other refs/heads/main vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|claim' | head -2 | cut -c1-200
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/feature vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|claim' | head -2 | cut -c1-200
jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main someone-else)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-lab/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|audience' | head -2 | cut -c1-200
```

<!-- gate: output -->
```text
Code: 400. Errors:
* error validating claims: claim "repository" does not match any associated bound claim values
Code: 400. Errors:
* error validating claims: claim "ref" does not match any associated bound claim values
# ...
Code: 400. Errors:
* error validating token: invalid audience (aud) claim: audience claim does not match any expected audience
```

The first failure is another repository, the second a feature branch (both
Step 42). The third is the right claims with the wrong audience (Step 43). The
audience check stops a token issued for one service from working at another.

Step 44 adds a second mount, `jwt-github`, that uses `oidc_discovery_url` for
GitHub's issuer. Vault accepted the config. The role has the same shape, bound
to the repository only.

```bash
$ kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault auth enable -path=jwt-github jwt
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-github/config oidc_discovery_url=https://token.actions.githubusercontent.com bound_issuer=https://token.actions.githubusercontent.com 2>&1 | head -2 | cut -c1-200
kubectl -n p11-11-vault exec -i vault-0 -- env VAULT_TOKEN=root vault write auth/jwt-github/role/ci-deploy - <<'JSON' | head -1
{ "role_type": "jwt", "user_claim": "repository", "bound_audiences": ["vault-lab"], "bound_claims": { "repository": "example-org/bookstore" }, "token_policies": ["ci-read"], "token_ttl": "5m" }
JSON
```

<!-- gate: output -->
```text
Success! Enabled jwt auth method at: jwt-github/
Success! Data written to: auth/jwt-github/config
Success! Data written to: auth/jwt-github/role/ci-deploy
```

Step 45 is a deliberate failure. The token the lab signed is offered to the
mount that trusts GitHub's keys. The signature check refuses it, which is the
correct result: the lab's key is not GitHub's key.

```bash
$ jwt=$(mkjwt "$(claims_for example-org/bookstore refs/heads/main vault-lab)")
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault write -field=token auth/jwt-github/login role=ci-deploy jwt="$jwt" 2>&1 | grep -E 'Code|signature|verif|key' | head -2 | cut -c1-200
```

<!-- gate: output -->
```text
Code: 400. Errors:
* error validating token: error verifying token signature: failed to verify id token signature
```

Two points for a real workflow:

- **The `sub` format.** For repositories created after 2026-07-15, or that opt
  in, GitHub's `sub` is immutable and carries the owner and repository IDs:
  `repo:OWNER@OWNER-ID/REPO@REPO-ID:ref:refs/heads/BRANCH`. Source: [GitHub
  OIDC reference][gh-oidc].
- **Pin the action.** GitHub's Vault guide uses `hashicorp/vault-action`, and
  its example pins that action to a commit. Do the same. Source: [GitHub's
  OIDC guide for HashiCorp Vault][gh-oidc-vault].

The Vault side is in the [JWT auth docs][vault-jwt]. Keys come from
`jwt_validation_pubkeys`, `jwks_url` or `oidc_discovery_url`, with one method
per mount. `user_claim` is the only role setting that is required, and every
other constraint is optional, so bind the ones you need.

### Part 9: OpenBao and the BSL change

HashiCorp moved its products from MPL 2.0 to the Business Source License v1.1
for future releases, starting on 2023-08-10. The restriction is use "to provide
a competitive offering to HashiCorp". End users may still copy, modify and
redistribute the code outside that exception ([announcement][bsl]).

The Vault repository's [LICENSE][vault-license] today names IBM as licensor.
The licensed work is "Vault Version 1.15.0 or later". Hosting or using it for
internal purposes within an organization is not a competitive offering. Each
version has a change date four years after it is published, and then converts
to MPL 2.0. IBM completed its acquisition of HashiCorp on 2025-02-27 ([IBM's
announcement][ibm]).

OpenBao's repository is MPL-2.0 ([repository][openbao]), and the project's site
calls it a Sandbox project at OpenSSF. Its [migration guide][openbao-migration]
says it was tested only from Vault 1.14.1 OSS to OpenBao 2.2.0, and that newer
Vault versions are "untested and unsupported". Its tokens differ: the guide
writes `[sbr].` for OpenBao where Vault uses `hvs.`, `hvb.` or `hvr.`. The
[migration policy][openbao-policy] aims for API compatibility only, and APIs
outside plugins, such as `/sys`, are not covered. Treat OpenBao as a tested
alternative for the calls in this part, not as a drop-in replacement.

Step 46 runs OpenBao 2.7.3 beside Vault 2.0.4, in its own restricted
namespace. The image is pinned by digest, with the tag in front. The Pod runs
in dev mode as UID 100, the one the image's Dockerfile adds, with group 1000
as in the Vault Pod. `HOME` is set to `/tmp`, the one writable path.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: openbao
  namespace: p11-11-bao
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: openbao
  namespace: p11-11-bao
  labels:
    app.kubernetes.io/name: openbao
spec:
  serviceAccountName: openbao
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: openbao
      image: ghcr.io/openbao/openbao:2.7.3@sha256:ba4b133eb9586630024e71a617e66f37f29cc3534cdd46a6233e098ceded8dc9
      args: ["server", "-dev", "-dev-root-token-id=root", "-dev-listen-address=0.0.0.0:8200"]
      env:
        - name: HOME
          value: /tmp
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests:
          cpu: 50m
          memory: 128Mi
        limits:
          memory: 256Mi
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
```

```bash
$ kubectl apply -f bao.yaml
kubectl -n p11-11-bao wait --for=condition=Ready pod/openbao --timeout=180s
kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault version
kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao version
```

<!-- gate: output -->
```text
serviceaccount/openbao created
pod/openbao created
pod/openbao condition met
Vault v2.0.4 (c9e9d1d4ddd4b55aae79a8949adffa9e96338720), built 2026-08-03T16:14:36Z
OpenBao v2.7.3 (0439ef5812538733afb277b4445a54706edc1db7), committed 2026-11-19T20:06:41Z
```

Step 47 runs the same Transit calls against OpenBao. Only the command changes.

```bash
$ B="kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao"
$B secrets enable transit
$B write -f transit/keys/bookstore-db >/dev/null
$B read transit/keys/bookstore-db | grep -E '^(name|type|latest_version) '
bct=$($B write -field=ciphertext transit/encrypt/bookstore-db plaintext="$PT")
echo "OpenBao ciphertext prefix: $(echo "$bct" | cut -d: -f1-2)"
$B write -f transit/keys/bookstore-db/rotate >/dev/null
$B read transit/keys/bookstore-db | grep -E '^latest_version '
$B write -field=ciphertext transit/rewrap/bookstore-db ciphertext="$bct" | cut -d: -f1-2
$B write -field=plaintext transit/decrypt/bookstore-db ciphertext="$bct" | base64 -d; echo
```

<!-- gate: output -->
```text
Success! Enabled the transit secrets engine at: transit/
latest_version            1
name                      bookstore-db
type                      aes256-gcm96
OpenBao ciphertext prefix: vault:v1
latest_version            2
vault:v2
lab-sentinel-7f3a91
```

The prefixes, the rotation, the rewrap and the decrypt all match Vault's. That
is the compatibility the migration policy aims for, and the lab checked it for
these Transit calls only.

Step 48 shows a difference. Vault tokens start `hvs.` and OpenBao tokens start
`s.`. A client that parses the prefix to tell the servers apart has to know
both.

```bash
$ vt=$(kubectl -n p11-11-vault exec vault-0 -- env VAULT_TOKEN=root vault token create -policy=default -ttl=5m -field=token)
bt=$(kubectl -n p11-11-bao exec openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=root bao token create -policy=default -ttl=5m -field=token)
echo "Vault token starts with ${vt%%.*}., OpenBao token starts with ${bt%%.*}."
```

<!-- gate: output -->
```text
Vault token starts with hvs., OpenBao token starts with s.
```

Practical guidance:

- The BSL matters if you offer the store to third parties. Hosting or using
  Vault for internal purposes within an organization is not a competitive
  offering under the LICENSE, so running it for your own teams is not what the
  change restricts.
- Choose OpenBao when the licence or the governance is the constraint. The
  guide's tested pair is Vault 1.14.1 to OpenBao 2.2.0. The lab's pair, Vault
  2.0.4 and OpenBao 2.7.3, is outside it, so test your own clients.
- Expect differences the API policy does not cover, such as `/sys` and the
  token prefixes in Step 48.

## Cited, not run

The lab did not run the items below. Each cites its source.

- **A real GitHub-minted token logging in to the lab's Vault.** The lab's
  generic runner job has `permissions: contents: read` only, so `id-token:
  write` is absent and it cannot request an OIDC token. The tokens in Steps 40
  to 45 are the lab's own. Sources: [GitHub OIDC reference][gh-oidc] and
  [GitHub's OIDC guide for HashiCorp Vault][gh-oidc-vault].
- **Flux and Argo CD decrypting SOPS output.** The lab runs KSOPS inside
  `kustomize build` only. Flux's kustomize-controller decrypts SOPS secrets
  when `spec.decryption` names `provider: sops` and a `secretRef` holding an
  age key whose name ends in `.agekey` ([Flux SOPS guide][flux-sops]). Argo CD
  strongly recommends populating secrets on the destination cluster and
  cautions against generating them into manifests at render time, and its page
  does not name KSOPS ([Argo CD secret management][argo-secrets]).
- **Kubernetes KMS v2 encryption of etcd with a real plugin.** [05.04][c05-04]
  already cites it, and kind has no plugin. The lab shows the DEK and KEK idea
  with Transit `datakey` only ([KMS provider][kms]).
- **External Secrets Operator against OpenBao.** The ESO page integrates
  OpenBao "by using the HashiCorp Vault Provider". It was tested with ESO
  v0.16.1 and OpenBao v2.2.0, and the page says it is not the latest
  documentation ([ESO OpenBao provider][eso-openbao]). The lab ran OpenBao
  Transit only.
- **Sealed Secrets key renewal and the other two scopes.** The lab ran the
  strict scope and a manual key loss and restore. The README gives a 30-day
  default renewal (`--key-renew-period`) and the namespace-wide and
  cluster-wide scopes ([README][sealed]).
- **SOPS with a cloud KMS key instead of age.** The lab used age only. The
  SOPS README lists AWS KMS, GCP KMS and Azure Key Vault among its recipient
  types ([SOPS repository][sops], [docs](https://getsops.io/docs/)).
- **The OpenBao fork point.** Secondary coverage says OpenBao was forked from
  Vault 1.14, and no primary source was opened, so this chapter does not state
  the fork point. It states only the migration guide's tested pair
  ([OpenBao migration guide][openbao-migration]; [The Register][register], a
  search result that was not opened).
- **Vault and OpenBao calls beyond Transit and token creation.** The guide
  calls newer Vault "untested and unsupported", and the policy does not cover
  `/sys` ([migration policy][openbao-policy]).

## How it works under the hood

Four patterns put a Secret in front of a Pod. They differ in where the
plaintext sits, who can decrypt it, and whether etcd ends up holding a Secret
object. The steps below point back to the output that shows each behaviour, and
the sources are in Further reading.

### SOPS and KSOPS

A SOPS file encrypts each value with AES-256-GCM and its own IV, as the
`ENC[AES256_GCM,data:...,iv:...]` values in Step 5 show, and it leaves keys and
metadata readable. Three parts matter here.

- **Data key, wrapped per recipient.** One data key encrypts the values. It is
  wrapped once for each recipient, and Step 9 shows the file listing two
  `recipient:` entries and then one. Removing a recipient drops a wrapped copy
  and keeps the data key, which is why Step 11b finds the password line
  unchanged.
- **MAC.** SOPS adds a MAC to the file, and the content that is not encrypted
  is still part of it ([common operations][sops-ops]).
- **Recipients.** `.sops.yaml` decides which recipients a new file gets, and
  `updatekeys` uses it to add or remove them ([config file][sops-config]).

KSOPS is a kustomize exec plugin. During `kustomize build` it decrypts the
listed files with the age key that `SOPS_AGE_KEY_FILE` points at, and it hands
a Secret to kustomize. The build needs `--enable-alpha-plugins` and
`--enable-exec`. The plaintext exists only inside the build process, which in a
pipeline is CI memory, and the cluster receives a plain Secret. Step 7 shows
the build refusing to run without the key.

### Sealed Secrets

The controller holds the private key and publishes the certificate. A client
seals offline with that certificate (Step 13), and the controller turns the
resulting SealedSecret into a Secret (Step 14). Under the default strict scope
the ciphertext is bound to a name and a namespace, and Step 15 shows a renamed
copy refused. The controller's key is a Secret with the label
`sealedsecrets.bitnami.com/sealed-secrets-key`, which is why the backup in Step
16 selects by that label. A fresh controller makes a new key (Step 17), and the
old SealedSecret stays locked under it (Step 18) until the backed-up key is
restored and the controller restarts (Step 19).

### ESO reconcile and PushSecret

ESO reads a provider on a schedule and keeps a Secret reconciled against it.
In Step 32 the ESO Secret followed a change in Vault within 8 seconds, with a
15-second `refreshInterval`. PushSecret runs the other way. It writes a
Kubernetes Secret, or a generator's output, to the provider. Its
`deletionPolicy` defaults to `None`, and with `Delete` removing the PushSecret
asks the provider to delete the value ([PushSecret][eso-push]). The lab's
Vault policy lacked `delete` at first, so the PushSecret stayed with a
deletion timestamp (Step 25b). [11.05](05-secrets-at-scale.md) covers the
reconcile loop and the stores.

### The CSI flow

1. The kubelet asks the driver's node plugin to mount the Pod's CSI volume.
   The node plugin needs host paths, which is why its namespace is privileged.
2. The driver calls the Vault provider. The PodSecurity warnings in Step 27
   list `providers-dir` among the `hostPath` volumes, so the two meet through
   a directory on the node.
3. The provider logs in to Vault as the ServiceAccount of the Pod that mounts
   the volume, and Vault checks that ServiceAccount's name and namespace
   against the role ([Vault CSI provider][vault-csi]).
4. The provider reads the listed objects, and the driver writes them as
   files. The Vault docs say secrets are read while the container is created,
   so the Pod waits for the mount.
5. With `secretObjects` set, the driver also creates a Kubernetes Secret, only
   once a Pod mounts the volume (Step 29) and only until the last such Pod goes
   (Step 31).

Rotation runs on its own loop and is alpha. With `enableSecretRotation` on, the
driver re-reads the source on its poll interval, and the re-read happens on the
first kubelet republish after that interval, so the timing depends on the
kubelet ([auto-rotation][csi-rotation]). The new value reaches the file and the
synced Secret, and environment variables are not updated, which Step 32 shows.

### Transit: key versions and rewrap

Transit encrypts and decrypts for a caller, and it does not store the data. The
ciphertext starts `vault:v1:`, where `v1` is the key version (Step 33). A
rotation adds version 2, new ciphertext uses it, and old ciphertext still
decrypts (Step 34). `rewrap` re-encrypts under the latest version without
revealing the plaintext, so a policy can allow it without allowing decrypt
(Steps 35 and 36). `min_decryption_version` archives the versions below it, and
ciphertext from one of them is refused afterwards (Steps 37 and 38). The key
that wraps a data key never leaves Vault (Step 39 and Diagram B).

### Vault JWT: what the login checks

Vault verifies the token's signature with the keys the mount trusts, which come
from `jwt_validation_pubkeys`, `jwks_url` or `oidc_discovery_url`. The role then
checks the audience and the claims. `bound_audiences` has to match one `aud`
exactly, and `bound_claims` maps claim names to the values the token must carry
([JWT auth][vault-jwt]). The lab saw each check fail separately. A token from
another repository or branch failed on the claim (Step 42), one for another
audience failed on the audience (Step 43), and one signed by the lab's key
failed on the signature at the mount that trusts GitHub (Step 45).

## Production notes

> **In production:** Back up the age key and the Sealed Secrets key, keep the
> copies outside the repository and the cluster, and drill the restore. The
> lab's restore worked because the backup predated the loss. The README says
> the controller renews its key every 30 days by default and that the backup
> must be taken again after each renewal, so retake it ([README][sealed]).

> **In production:** SOPS also encrypts with AWS KMS, GCP KMS and Azure Key
> Vault ([SOPS repository][sops]). A cloud KMS recipient moves custody onto the
> permissions of that cloud key, so review them as you would the age
> recipients. When a recipient leaves, run `sops updatekeys`, then `sops rotate
> -i`. Removal alone keeps the data key, and the lab's removed recipient still
> read the committed copy. Then rotate the secret at its source, because the
> old value is known.

> **In production:** Turn on encryption at rest, as [05.04][c05-04] explains.
> Three of the four patterns leave a Secret object in etcd: SOPS, Sealed Secrets
> (the Secret the controller makes) and ESO. CSI leaves one only when
> `secretObjects` syncs it. Without encryption at rest, those values sit in
> etcd as plain text.

> **In production:** Apply Secrets server-side. Client-side apply writes the
> value into the last-applied annotation, and in Step 30b the count fell from
> two lines to one.

> **In production:** Scope ESO RBAC to the namespaces that need it, as the lab
> did with `scopedRBAC`. Set an audience on the Vault role, which the ESO Vault
> page requires from Vault 1.21 ([ESO Vault provider][eso-vault]). Match the
> PushSecret policy to `deletionPolicy`: with `Delete`, the Vault policy needs
> `delete` on the paths, or deletion hangs on a 403. Keep `refreshInterval`
> shorter than any dynamic lease, as [11.05](05-secrets-at-scale.md) says.

> **In production:** The CSI node plugin is the one privileged exception.
> Record it in the registry with its reason and an expiry, and keep its
> namespace to the driver and the provider. Rotation is alpha and off by
> default, and a value read from an environment variable needs a Pod restart
> after a rotation, or a controller such as Reloader. The provider image sets
> no user, so it runs as root. Review that image before you pin it.

> **In production:** Dev mode is not production. This chapter's Vault runs in
> dev mode, with an in-memory store and a known root token, for the lab only.
> [15.05][c15-05] covers the production setup, and enabling an audit device is
> part of it.

> **In production:** Bind every JWT role to the repository, the branch and the
> workflow. The lab's role binds `ref` and `job_workflow_ref`, which is why the
> feature branch failed in Step 42, and a role bound only to the repository has
> no such check. Keep TTLs short, bind exact values, and consider the immutable
> `sub` format that repositories created after 2026-07-15 use.

> **In production:** Decide the licence before the server. Vault moved to the
> Business Source License on 2023-08-10, and OpenBao is MPL-2.0. Test any
> OpenBao migration against the versions its migration guide tested: Vault
> 1.14.1 OSS with OpenBao 2.2.0. The guide calls newer Vault versions untested,
> and the token prefixes differ.

> **In production:** Default-deny the namespaces that hold secrets, then allow
> only the callers that need them. See [02.06][c02-06] for network policies and
> [15.05][c15-05] for the full allow set.

## Quick Reference

Secure forms only. The lab's `VAULT_TOKEN=root` is the dev-mode root, so the
Vault commands below leave the token to your environment.

```bash
age-keygen -o age.key
sops encrypt secret.yaml > secret.enc.yaml
sops updatekeys -y secret.enc.yaml
sops rotate -i secret.enc.yaml
kustomize build --enable-alpha-plugins --enable-exec . \
  | kubectl apply --server-side -f -
kubeseal --controller-name sealed-secrets-controller \
  --controller-namespace p11-11-sealed-ctl --fetch-cert > pub.pem
kubectl -n p11-11-sealed-ctl get secret \
  -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  | sed '/^ *\(uid\|resourceVersion\|creationTimestamp\): /d' \
  > sealed-key-backup.yaml
```

Move `age.key` and `sealed-key-backup.yaml` to escrow at once. Both hold
private keys, and neither goes in Git.

Installs are pinned: each chart archive is checked against the SHA-256 the
project publishes, and each image is set by digest with its tag in front.
Steps 12, 20, 23 and 27 hold the install commands.

```bash
vault write -f transit/keys/bookstore-db/rotate
vault write -field=ciphertext transit/rewrap/bookstore-db ciphertext="$CT"
vault write transit/keys/bookstore-db/config min_decryption_version=2
```

The policy for a token that may rewrap and may not decrypt:

```hcl
path "transit/rewrap/bookstore-db" { capabilities = ["update"] }
```

The JWT role for one repository, one branch and one workflow:

```json
{
  "role_type": "jwt",
  "user_claim": "repository",
  "bound_audiences": ["vault-lab"],
  "bound_claims": {
    "repository": "example-org/bookstore",
    "ref": "refs/heads/main",
    "job_workflow_ref": "example-org/bookstore/.github/workflows/deploy.yml@refs/heads/main"
  },
  "token_policies": ["ci-read"],
  "token_ttl": "5m",
  "token_max_ttl": "10m"
}
```

The `.sops.yaml` file, as a fragment. Put your own public key in place of the
placeholder:

```yaml
creation_rules:
  - path_regex: secret.*\.yaml$
    encrypted_regex: '^(data|stringData)$'
    age: <your age public key>
```

The KSOPS generator, complete. kustomize consumes it, so nothing applies it:

```yaml
apiVersion: viaduct.ai/v1
kind: ksops
metadata:
  name: bookstore-db
  annotations:
    config.kubernetes.io/function: |
      exec:
        path: ksops
files:
  - ./secret.enc.yaml
```

The SecretProviderClass for a file-only mount, complete. It is not a Pod, so
the baseline from [01.01](../01-core-workloads/01-pods.md#baseline) applies
to the Pod that mounts it, as in Step 28:

```yaml
apiVersion: secrets-store.csi.x-k8s.io/v1
kind: SecretProviderClass
metadata:
  name: vault-bookstore-db
  namespace: p11-11-csi-file
spec:
  provider: vault
  parameters:
    roleName: csi
    vaultAddress: http://vault.p11-11-vault.svc:8200
    objects: |
      - objectName: POSTGRES_PASSWORD
        secretPath: secret/data/bookstore/db
        secretKey: POSTGRES_PASSWORD
```

The ExternalSecret, complete, as Step 24 applies it:

```yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bookstore-db
  namespace: p11-11-eso-app
spec:
  refreshInterval: 15s
  secretStoreRef:
    name: vault
    kind: SecretStore
  target:
    name: bookstore-db
    creationPolicy: Owner
  dataFrom:
    - extract:
        key: bookstore/db
```

A SealedSecret, as a fragment. The name and namespace must match the object
you sealed for, because the strict scope binds them:

```yaml
spec:
  encryptedData:
    POSTGRES_PASSWORD: <ciphertext from kubeseal>
```

Checklist before a secret-delivery change ships:

- [ ] The age key and the Sealed Secrets key are backed up, escrowed and
  restored in a drill.
- [ ] Every SOPS recipient is in `.sops.yaml`, and `updatekeys` ran after the
  last change to the list.
- [ ] Secrets are applied server-side, and encryption at rest is on.
- [ ] Each Vault role binds the repository, the branch and the workflow.
- [ ] Each namespace that holds secrets has a default-deny NetworkPolicy.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **A recipient is removed from a SOPS file. What can they still read, and
   what do you do?**
    <details><summary>Show answer</summary>

    Every copy committed while they were a recipient. In Step 11 the removed
    key still decrypted the committed copy, and in Step 10 the new file refused
    it. Removal drops one wrapped copy of the data key and leaves the data key
    unchanged, so the password line did not change in Step 11b. Run `sops
    updatekeys`, then `sops rotate -i`, which changes every encrypted value.
    Then rotate the secret at its source, because the old value is known.

    </details>

2. **A SealedSecret does not unseal after a rebuild. Why, and how is that
   prevented?**
    <details><summary>Show answer</summary>

    The rebuilt cluster has a new controller with a new key, and the
    SealedSecret was sealed to the old public key (Step 18). A backup of the key
    Secret, taken before the loss, prevents it. Restoring it and restarting the
    controller unsealed the same SealedSecret in Step 19.

    </details>

3. **Which patterns leave a Secret in etcd, and which can avoid it?**
    <details><summary>Show answer</summary>

    SOPS, the Secret that the Sealed Secrets controller makes, and the ESO
    Secret each left one in Step 30. The SealedSecret object itself holds only
    ciphertext. CSI in its file-only form left none. CSI with `secretObjects`
    left one while a Pod mounted it. The price of the file-only form is a
    privileged driver namespace. Apply server-side so the last-applied
    annotation holds no second copy.

    </details>

4. **A CSI-synced Secret vanishes when the Deployment that mounts it is
   removed. Why?**
    <details><summary>Show answer</summary>

    The driver creates the Secret only while a Pod mounts the volume, and it
    deletes it when the last such Pod goes (Step 31). A CSI-synced Secret is not
    a durable copy. Use ESO or Sealed Secrets when the Secret has to outlive
    its consumers.

    </details>

5. **What do a rewrap-only token and `min_decryption_version` do?**
    <details><summary>Show answer</summary>

    The rewrap-only token moves ciphertext to the latest key version, and
    Vault refused it on decrypt with a 403 (Steps 35 and 36).
    `min_decryption_version` set to 2 retires version 1. Afterwards the old
    ciphertext is refused and a rewrapped copy still decrypts (Steps 37 and 38).
    Retire a version only after every stored ciphertext has been rewrapped.

    </details>

6. **(Security) A Vault JWT role is bound only to the repository. What does a
   job on a feature branch get, and what do you add?**
    <details><summary>Show answer</summary>

    It gets the role's policies, because nothing in the role checks the branch
    or the workflow. Add `bound_claims` for `ref` and `job_workflow_ref`. The
    lab's role binds both, and its feature-branch token was refused in Step 42.
    Keep the audience bound (Step 43) and the TTL short.

    </details>

7. **OpenBao versus Vault: what differs, and what does the migration guide say
   about versions?**
    <details><summary>Show answer</summary>

    The licences differ. Vault moved to the Business Source License in 2023, and
    OpenBao is MPL-2.0. The migration guide tested Vault 1.14.1 OSS with OpenBao
    2.2.0 and calls newer Vault versions untested and unsupported. The token
    prefixes differ too (Step 48). Test your migration against the versions you
    run.

    </details>

## Further reading

- **Rosso et al., _Production Kubernetes_, ch.7, "Secret Management"**: the
  external-secret-manager model and the operational trade-offs of syncing,
  mounting and injecting secrets.
- **Ibryam and Huss, _Kubernetes Patterns_ 2e, ch.25, "Secure Configuration"**:
  sensitive configuration as a pattern.
- [SOPS][sops], and its [age usage][sops-age], [common operations][sops-ops]
  and [config file][sops-config] pages.
- [age README][age-readme] and [KSOPS][ksops].
- [Sealed Secrets README][sealed].
- [Kubernetes, encryption at rest][encrypt-data] and the [KMS provider][kms].
- [External Secrets, PushSecret][eso-push] and the [Vault
  provider][eso-vault].
- [Secrets Store CSI, sync][csi-sync] and [rotation][csi-rotation], and the
  [Vault CSI provider][vault-csi].
- [Vault Transit][vault-transit], its [API][vault-transit-api], and [JWT
  auth][vault-jwt].
- [GitHub OIDC claims][gh-oidc] and [OIDC with Vault][gh-oidc-vault].
- [HashiCorp's licence change][bsl] and the [OpenBao migration
  guide][openbao-migration].

[c11-05]: 05-secrets-at-scale.md
[c05-04]: ../05-security/04-secrets-and-cluster-hardening.md
[c03-02]: ../03-config-and-storage/02-secrets.md
[c07-04]: ../07-delivery/04-gitops-argocd.md
[c05-02]: ../05-security/02-pod-security.md
[c07-03]: ../07-delivery/03-cicd-pipeline.md
[c05-04-s4]: ../05-security/04-secrets-and-cluster-hardening.md#4-attack-view-read-the-secret-out-of-etcd-from-inside-the-node
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48671970963
[c15-05]: ../15-day-to-day-production-ops/05-production-secrets-vault-eso.md
[c05-09]: ../05-security/09-running-security-on-a-platform-team.md
[c02-06]: ../02-networking/06-network-policies.md
[sealed]: https://github.com/bitnami/sealed-secrets/blob/main/README.md
[encrypt-data]: https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/
[kms]: https://kubernetes.io/docs/tasks/administer-cluster/kms-provider/
[pss]: https://kubernetes.io/docs/concepts/security/pod-security-standards/
[pss-baseline]: https://kubernetes.io/docs/concepts/security/pod-security-standards/#baseline
[age]: https://github.com/FiloSottile/age/releases/tag/v1.4.0
[age-readme]: https://github.com/FiloSottile/age/blob/main/README.md
[sops]: https://github.com/getsops/sops
[sops-age]: https://getsops.io/docs/usage/identities/age/
[sops-ops]: https://getsops.io/docs/usage/common-operations/
[sops-config]: https://getsops.io/docs/usage/identities/config-file/
[ksops]: https://github.com/viaduct-ai/kustomize-sops
[flux-sops]: https://fluxcd.io/flux/guides/mozilla-sops/
[argo-secrets]: https://argo-cd.readthedocs.io/en/stable/operator-manual/secret-management/
[rel-sops]: https://github.com/getsops/sops/releases/tag/v3.13.3
[rel-ksops]: https://github.com/viaduct-ai/kustomize-sops/releases/tag/v4.5.1
[rel-kustomize]: https://github.com/kubernetes-sigs/kustomize/releases/tag/kustomize%2Fv5.8.3
[rel-sealed]: https://github.com/bitnami/sealed-secrets/releases/tag/v0.41.2
[rel-eso]: https://github.com/external-secrets/external-secrets/releases/tag/helm-chart-2.12.0
[idx-sealed]: https://bitnami.github.io/sealed-secrets/index.yaml
[idx-csi]: https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts/index.yaml
[idx-vault]: https://helm.releases.hashicorp.com/index.yaml
[csi-sync]: https://secrets-store-csi-driver.sigs.k8s.io/topics/sync-as-kubernetes-secret
[csi-rotation]: https://secrets-store-csi-driver.sigs.k8s.io/topics/secret-auto-rotation
[vault-csi]: https://developer.hashicorp.com/vault/docs/platform/k8s/csi
[vault-transit]: https://developer.hashicorp.com/vault/docs/secrets/transit
[vault-transit-api]: https://developer.hashicorp.com/vault/api-docs/secret/transit
[vault-jwt]: https://developer.hashicorp.com/vault/docs/auth/jwt
[vault-audit]: https://developer.hashicorp.com/vault/docs/audit
[eso-push]: https://external-secrets.io/latest/api/pushsecret/
[eso-vault]: https://external-secrets.io/latest/provider/hashicorp-vault/
[eso-openbao]: https://external-secrets.io/latest/provider/openbao/
[gh-oidc]: https://docs.github.com/en/actions/reference/security/oidc
[gh-oidc-vault]: https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-hashicorp-vault
[bsl]: https://www.hashicorp.com/en/blog/hashicorp-adopts-business-source-license
[vault-license]: https://github.com/hashicorp/vault/blob/main/LICENSE
[ibm]: https://newsroom.ibm.com/2025-02-27-ibm-completes-acquisition-of-hashicorp,-creates-comprehensive,-end-to-end-hybrid-cloud-platform
[openbao]: https://github.com/openbao/openbao
[openbao-migration]: https://openbao.org/docs/guides/migration/
[openbao-policy]: https://openbao.org/community/policies/migration/
[register]: https://www.theregister.com/2023/12/08/hashicorp_openbao_fork/
