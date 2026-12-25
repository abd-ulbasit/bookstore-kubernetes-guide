# PKI and workload identity: cert-manager, SPIFFE and SPIRE

> A certificate is an identity with an expiry. The lab builds a hierarchy,
> issues leaves with cert-manager, distributes trust, runs ACME against
> Pebble, writes a PodCertificateRequest signer, runs SPIRE, issues an
> istio-csr SVID in ambient mode, and builds an inventory of the non-human
> identities that result.

**Estimated time:** ~40 min read · ~20 min hands-on (the script takes about 19
min on the runner, about 16 of them waiting for one kubelet refresh)

**Prerequisites:** [Part 05 ch.01](../05-security/01-authn-authz-rbac.md):
RBAC and ServiceAccounts · [Part 05 ch.02](../05-security/02-pod-security.md):
the baseline · [Part 05 ch.03](../05-security/03-supply-chain.md): pinned
images · [Part 05 ch.04](../05-security/04-secrets-and-cluster-hardening.md):
secrets at rest · [11.04](04-service-mesh.md): the mesh and mTLS ·
[11.05](05-secrets-at-scale.md): secrets at scale

**You'll know after this:**

- why the root key stays offline, what a pathlength of 0 and name constraints
  add to an intermediate, and what the verifier enforces that the signer does
  not. The lab shows the verifier refusing a name with error 47, permitted
  subtree violation.
- why a one-hour leaf can stand in for a revocation list, and why Kubernetes
  has no way to revoke a certificate it issued. The question is still open in
  [kubernetes/kubernetes#18982](https://github.com/kubernetes/kubernetes/issues/18982).
- how a cert-manager Certificate's `duration` and `renewBefore` set when it
  renews, and how to find the object in the chain that holds the failure.
- how to write a PodCertificateRequest signer whose RBAC covers one signer
  name and nothing else.
- what an X509-SVID and a JWT-SVID each prove, and why a JWT-SVID must name
  its audience.
- how to start an inventory of the non-human identities a cluster holds.

**Tier A (kind).** The hands-on runs on a disposable kind cluster that you
own. It installs cluster-scoped controllers, so do not run it on a shared
cluster.

<!-- tags: security, pki, cert-manager, spiffe, spire, workload-identity, istio, non-human-identity -->

## Why this exists

Most of this guide has treated identity as a ServiceAccount: a name the API
server knows, with a token and RBAC bindings. That covers calls to the API. It
does not cover a Pod that calls another Pod over TLS, a database that wants a
client certificate, or a job that presents a token to a remote service. Those
identities are certificates or signed tokens, and both expire.

The [OWASP Top 10 for non-human
identities](https://owasp.github.io/www-project-non-human-identities-top-10/2025/top-10-2025)
names the failures this chapter is built to prevent. NHI1 is improper
offboarding: an identity outlives the workload that used it. NHI5 is an
overprivileged identity, one that can do more than its job needs. NHI7 is
long-lived secrets. A long-lived certificate copied to several hosts is an
NHI7 problem. If nobody tracks it, it is an NHI1 problem as well.

Public certificates are getting shorter by rule. The CA/Browser Forum ballot
SC-081v3 cuts the maximum validity of public TLS certificates from 398 days to
47 days, on a schedule that runs from March 2026 to March 2029 ([ballot
text](https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/)).
The Let's Encrypt profiles page gives the two dates that matter here: 100 days
from March 15, 2027, and 47 days from March 15, 2029
([profiles](https://letsencrypt.org/docs/profiles/)). A renewal that a person
does by hand, once a year, does not fit that schedule, so renewal has to be
automated.

Revocation is the other half of the problem. Let's Encrypt turned off OCSP on
August 6, 2025, and publishes revocation only through CRLs, citing privacy
([announcement](https://letsencrypt.org/2025/08/06/ocsp-service-has-reached-end-of-life.html)).
Kubernetes has no revocation list for the certificates it signs, and the issue
that asks for one has been open since December 2015. The CIS Kubernetes
Benchmark makes the same point about client certificates for users ([CIS item
3.1.1](https://tenable.com/audits/items/CIS_Kubernetes_v1.23_v1.0.1_Level_1_Master.audit:d21d4a746a494fe16227b8a7328bb4da)).
So the design has to make a stolen certificate worthless by expiry, not by
revocation.

## Mental model

A certificate chain has anchors, issuers and leaves. An anchor is a root that
other machines trust because it is listed in their trust bundle. The root
signs a small number of intermediates, and each intermediate issues leaves,
the certificates that workloads present. A verifier walks from the leaf up to
an anchor it already trusts and checks every link on the way. Each link can
carry constraints. A pathlength of 0 says the intermediate may not issue
further intermediates. Name constraints say which names it may sign for. The
verifier checks both, so a signer can issue a name it should not and the chain
still fails verification. That gap is the subject of the lab's deliberate
failure.

Identity is a name in the certificate. On the public web that is a DNS name.
In SPIFFE it is a single URI, a `spiffe://` ID, and an X509-SVID carries
exactly one. The certificate proves that a key holder was issued that name. It
does not prove the holder is still allowed to use it. Short lifetimes close
that gap. A leaf that lasts an hour gives a thief a short window, and that
replaces the revocation list Kubernetes does not have. Short lifetimes move
the work into renewal, so the renewal path needs the same care as the first
issuance.

The trust bundle rotates slowly. Leaves change every hour or every day, but
the root they chain to can stay for years. When a root is replaced, the new
one joins the bundle first, reaches every place that trusts it, and only then
does the old one leave. trust-manager distributes the bundle into namespaces
that carry the right label, so a namespace without the label gets nothing, and
a bad bundle reaches only the namespaces that select it.

## Threats and controls

Each row is a threat specific to certificates and identity. The control column
is what this chapter teaches. The last column says where the topic goes
deeper.

| Threat | Control this chapter teaches | Goes deeper |
|---|---|---|
| Stolen intermediate key | Root stays offline. Both intermediates have pathlength 0, and the workload intermediate has name constraints, so a verifier accepts its signatures only for the permitted names | [05.01](../05-security/01-authn-authz-rbac.md) |
| Mis-issued name | The verifier enforces the constraints the signer does not. cert-manager issued the outsider, and openssl refused it | [11.04](04-service-mesh.md) |
| Leaked leaf key | One-hour leaves, renewed by cert-manager, so a copied key is useful for a short window | [11.04](04-service-mesh.md) |
| Expiry outage | `renewBefore` renews early, and the metrics let an alert see a Certificate near its end | [18](../18-devsecops-practice/README.md) |
| Poisoned trust store | Bundles reach only labelled namespaces. A new root is added before the old one is removed | [11.04](04-service-mesh.md) |
| Stolen bearer JWT | A JWT-SVID has a short life and an audience. A service rejects a token meant for another audience | [11.04](04-service-mesh.md) |
| Identity issued to anything on the node | The PodCertificateRequest signer may sign for one signer name. It denies a request from an intruder | [05.01](../05-security/01-authn-authz-rbac.md) |
| NHI sprawl | An inventory of every identity, the roles bound to it, its token lifetime, and whether anything still uses it | [18](../18-devsecops-practice/README.md) |

Three rows point at upstream material. The trust-manager documentation covers
the bundle model and the default trust package, including the release that
replaced an affected package
([trust-manager](https://cert-manager.io/docs/trust/trust-manager/)). The
JWT-SVID standard says validators reject a token without an `aud` claim, that
a single audience is strongly recommended, and that a bearer token can be
replayed by whoever holds it
([JWT-SVID](https://github.com/spiffe/spiffe/blob/main/standards/JWT-SVID.md)).
For the mesh row, istio-csr is set up to pin the root statically instead of
discovering it, because discovery could let someone who steals a signer token
hijack the signer
([istio-csr](https://cert-manager.io/docs/usage/istio-csr/)).

## Diagrams

Three diagrams carry this chapter. The first is the CA hierarchy Part 1 builds
with openssl. The second is the chain of objects cert-manager creates for one
Certificate. The third is the path a Pod's certificate and a SPIRE SVID take.

```mermaid
flowchart TD
    root["Offline root<br/>CA:TRUE, pathlen:1"]
    wl["Workload intermediate<br/>CA:TRUE, pathlen:0<br/>permitted DNS p11-12.test<br/>permitted URI lab.example.com"]
    mesh["Mesh intermediate<br/>CA:TRUE, pathlen:0"]
    leaf["catalog leaf<br/>DNS catalog.p11-12.test"]
    root --> wl
    root --> mesh
    wl --> leaf
```

`pathlen:1` lets the root sign one level of CA below it. Both intermediates
are `pathlen:0`, so neither can sign another CA. The workload intermediate
also carries name constraints, so a leaf it signs is valid only for DNS names
under `p11-12.test` and URIs whose host is `lab.example.com`. The mesh
intermediate has none, because the mesh identities in Part 7 live under
`spiffe://cluster.local`, which the workload intermediate's URI constraint
would not allow. That makes the mesh intermediate the less constrained of the
two.

```mermaid
flowchart LR
    cert["Certificate"] --> cr["CertificateRequest"]
    cr --> order["Order<br/>ACME issuers only"]
    order --> chall["Challenge<br/>ACME issuers only"]
```

A CA issuer, which is what Part 2 uses, stops at the CertificateRequest. The
[troubleshooting guide](https://cert-manager.io/docs/faq/troubleshooting/)
reads the chain in this order, from the Certificate down.

```mermaid
sequenceDiagram
    participant K as kubelet
    participant API as API server
    participant PS as PCR signer
    participant SS as SPIRE server
    participant SA as SPIRE agent
    participant W as workload
    K->>API: create PodCertificateRequest
    PS->>API: status Issued with certificateChain and beginRefreshAt
    API-->>K: kubelet reads the status
    K->>API: new request when beginRefreshAt passes
    SA->>SS: node attestation with k8s_psat
    SS-->>SA: agent SPIFFE ID
    W->>SA: fetch X509-SVID over the Workload API
    SA-->>W: SVID, cached on the agent
```

The top half is the Kubernetes path: the kubelet files a PodCertificateRequest
and a signer answers it. The bottom half is SPIRE: the agent attests its node
to the server, and the workload asks its local agent for an SVID.

## Hands-on: PKI and workload identity on a kind cluster

**Tier A (kind).** The lab runs on a disposable kind cluster that you own, and
only there: it installs CRDs, webhooks and ClusterRoles, and the script
refuses to start when cert-manager, SPIRE or Istio is already installed. Do
not run it against a shared cluster.

The lab has eight parts, all in one script, `labs/11-12.sh`: an openssl
hierarchy (Part 1), cert-manager on it (Part 2), trust-manager (Part 3), ACME
against Pebble (Part 4), a PodCertificateRequest signer (Part 5), SPIRE (Part
6), an istio-csr SVID in Istio ambient (Part 7) and an inventory of the
non-human identities (Part 8). The root key never reaches the cluster. Only
the workload intermediate and the mesh intermediate go into Secrets.

Steps 5a to 5g of Part 4 are the exception. They run in a second script,
[labs/11-12-teach.sh](../examples/security-lab/labs/11-12-teach.sh), on its
own cluster.

**Run it with its script.** The blocks below show what
[labs/11-12.sh](../examples/security-lab/labs/11-12.sh) runs, so do not paste
them as they stand. From the root of the repository:
`bash full-guide/examples/security-lab/labs/11-12.sh`. For steps 5a to 5g the
script is `11-12-teach.sh`, run the same way. Both need a kubectl context on
a kind cluster that you own.

The blocks are copied from the recorded run and use variables and helpers
that the script sets up. Steps that show a failure on purpose say so in their
first line.

### Lab header

- **Run.** GitHub Actions run 48676379256, attempt 1, on commit a1909dd:
  <https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48676379256>.
  It passed on its fourth run, and all eight parts ran. The script took
  about 19 minutes on the runner, about 16 of them waiting for one kubelet
  refresh in Part 5.
- **Steps 5a to 5g.** GitHub Actions run 51187144593, attempt 1, on commit
  86f5176, the harness's temporary commit of the working tree on 3d5f59f4. It
  ran on a GitHub-hosted runner, not on the lab host, and the script exited 0.
  At the end the kind node used 746.9MiB, and memory pressure averaged 0.00
  over 10 seconds (PSI avg10). The run is [this one][run-5a-5g].
- **Transcript and script.** The transcript is
  [evidence/11-12.txt](../examples/security-lab/evidence/11-12.txt). The
  script is [labs/11-12.sh](../examples/security-lab/labs/11-12.sh), and for
  steps 5a to 5g it is
  [labs/11-12-teach.sh](../examples/security-lab/labs/11-12-teach.sh).
- **Tier A.** kind Kubernetes v1.37.0 (kind v0.33.0), kubectl v1.37.2,
  Helm v3.22.1. The kind node is a container, so the whole cluster of
  labs/11-12.sh, with every component it installs, shared one runner. The
  runner was Ubuntu 26.04.1 with 4 vCPU and about 16 GiB of memory.
- **Versions.** cert-manager chart v1.21.3, trust-manager v0.26.0, istio-csr
  v0.20.0, SPIRE 1.16.0 via the hardened chart 0.31.1 (spire-crds 0.6.1),
  Istio 1.32.1, cmctl v2.6.2, Pebble 2.10.3.
- **Tools checked.** The Istio and cmctl archives print OK against their
  pinned checksums. Each OCI chart pull prints that its digest matches the
  pinned value, and the SPIRE charts print OK against the digests in the
  repository index. Third-party images are pinned by digest.
- **Refusal.** The script stops if cert-manager, SPIRE or Istio already exists
  (step 0b).
- **Namespaces.** Every `p11-12-*` namespace is `restricted` except
  `p11-12-spire-system`. That one is `privileged` because the SPIRE agent
  needs hostPID, hostNetwork, root and a hostPath, and the CSI driver is
  privileged with bidirectional mount propagation. It is registered in
  `security/namespace-exceptions.yaml`, expiring 2027-06-30. `istio-system` is
  `privileged` under its existing entry. The SPIRE server runs `restricted` in
  `p11-12-spire-server`.
- **No NetworkPolicy, except in steps 5a to 5g.** The `p11-12-*` namespaces of
  [labs/11-12.sh](../examples/security-lab/labs/11-12.sh) carry no
  default-deny NetworkPolicy, and that script wrote no allow rules for the
  ACME solver, SPIRE or istio-csr paths. The `p11-12-acme` namespace of the
  second script has a default-deny policy and the solver rules. Its
  `p11-12-cert-manager` namespace has no policy. The baseline in
  [02.06](../02-networking/06-network-policies.md) asks for one in production.
  Apart from those steps, this lab does not test network isolation.
- **Quiet checks.** The script also runs checks that write to the job summary
  and not to the transcript. It exits 1 if any fails, and the job exited 0.
  This chapter quotes none of them and claims only that.
- **Cleanup.** The script removes the `p11-12-*` namespaces, the CRDs and the
  webhooks it installed, and the `istio-system` namespace it created.
  Deletions are requested, not awaited.

**What did not work the first time.** Three runs failed and the fourth
passed. The failures led to five changes to the script.

1. The PodCertificateRequest signer first issued nothing. The API server
   rejected the status with `status.beginRefreshAt: Invalid value: ... must be
   at least 10 minutes after status.notBefore`. The API reference does not
   state that limit, so the lab found it by reading the error. The signer now
   asks for a refresh 11 minutes after issue. An earlier try also wrote a
   stray `+` into a date format, which is fixed.
2. SPIRE issued no identity. A ClusterSPIFFEID without `className` is ignored
   by the chart's controller manager, which runs with `className:
   p11-12-spire-server-spire` and `watchClassless: false`. Once the entry
   existed, the agent still answered `No identity issued` for a few seconds
   until it synced, so the lab polls.
3. ztunnel's config dump lists each identity's serial number and validity but
   no PEM. The lab finds the issued certificate among cert-manager's
   CertificateRequests by that serial, with istio-csr set to keep them
   (`preserveCertificateRequests: true`).
4. The trust-manager webhook was not answering right after `helm install
   --wait`. The lab now waits for a server-side dry run to succeed.
5. The rotation step in Part 3 first added an intermediate to the Bundle. It
   now adds a second root, because trust-manager's own advice is to trust
   roots.

### Part 0: tools, pinned and checked

**Step 0: tools, pinned and checked.** The script first checks the kube
context, with the kind cluster's name replaced by a placeholder. The script
refuses to run against a context that does not start with `kind-`.

```bash
kubectl config current-context | sed 's/^\(kind-\).*/\1<name>/'
```

<!-- gate: output -->
```text
kind-<name>
```

```bash
get_tool istioctl "https://github.com/istio/istio/releases/download/$ISTIO_VERSION/istioctl-$ISTIO_VERSION-$ISTIOCTL_ARCH.tar.gz" "$ISTIOCTL_SHA" istioctl && istioctl version --remote=false
```

<!-- gate: output -->
```text
istioctl-1.32.1-linux-amd64.tar.gz: OK
client version: 1.32.1
```

```bash
get_tool cmctl "https://github.com/cert-manager/cmctl/releases/download/$CMCTL_VERSION/cmctl_$CMCTL_ARCH.tar.gz" "$CMCTL_SHA" cmctl && cmctl version --client --short 2>&1 | head -1
```

<!-- gate: output -->
```text
cmctl_linux_amd64.tar.gz: OK
Client Version: v2.6.2
```

**Step 0b: the cluster must not already hold cert-manager, SPIRE or Istio.**
The script counts the CRDs of those components and the namespaces a previous
run or Istio would have left. It stops unless both counts are zero.

<!-- gate: output -->
```text
cluster-wide CRDs from these components: 0; namespaces from an earlier run or from Istio: 0
```

### Part 1: an offline root, an intermediate with constraints, and a CRL

Part 1 uses only openssl and needs no cluster. The root signs the two
intermediates in step 1 and signs nothing after that.

The script builds the hierarchy before it prints anything. The root key is
encrypted and kept in `offline/`, a directory no later step mounts or uploads.
In production it sits in an HSM or on air-gapped media, and the lab's
passphrase is a throwaway. The root, then each intermediate, come from these
commands. They are shown here without the `2>/dev/null` redirections the
script adds:

```bash
openssl ecparam -name secp384r1 -genkey -noout | openssl pkcs8 -topk8 -v2 aes-256-cbc -passout env:ROOTPASS -out offline/root.key
openssl req -x509 -new -key offline/root.key -passin env:ROOTPASS -sha384 -days 3650 -subj "/O=p11-12 lab/CN=p11-12 offline root" -addext "basicConstraints=critical,CA:true,pathlen:1" -addext "keyUsage=critical,keyCertSign,cRLSign" -out root.crt
for n in workload mesh; do
  openssl ecparam -name prime256v1 -genkey -noout -out int-$n.key
  openssl req -new -key int-$n.key -subj "/O=p11-12 lab/CN=p11-12 $n intermediate" -out int-$n.csr
  openssl x509 -req -in int-$n.csr -CA root.crt -CAkey offline/root.key -passin env:ROOTPASS -CAcreateserial -days 365 -sha384 -extfile int-$n.ext -out int-$n.crt
done
```

The extension file for the workload intermediate is where the constraints come
from. `pathlen:0` forbids a CA below it, and the critical name constraint
permits one DNS name and one URI host. This is `int-workload.ext`:

```ini
basicConstraints=critical,CA:true,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
nameConstraints=critical,permitted;DNS:p11-12.test,permitted;URI:lab.example.com
```

The mesh intermediate's `int-mesh.ext` has no name constraint:

```ini
basicConstraints=critical,CA:true,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
```

**Step 1: the offline root signs two intermediates, then goes offline.**

```bash
openssl x509 -in root.crt -noout -subject -issuer -ext basicConstraints
```

<!-- gate: output -->
```text
subject=O=p11-12 lab, CN=p11-12 offline root
issuer=O=p11-12 lab, CN=p11-12 offline root
X509v3 Basic Constraints: critical
    CA:TRUE, pathlen:1
```

```bash
openssl x509 -in int-workload.crt -noout -subject -issuer -ext basicConstraints,nameConstraints
```

<!-- gate: output -->
```text
subject=O=p11-12 lab, CN=p11-12 workload intermediate
issuer=O=p11-12 lab, CN=p11-12 offline root
X509v3 Basic Constraints: critical
    CA:TRUE, pathlen:0
X509v3 Name Constraints: critical
    Permitted:
      DNS:p11-12.test
      URI:lab.example.com
```

```bash
openssl x509 -in int-mesh.crt -noout -subject -issuer -ext basicConstraints
```

<!-- gate: output -->
```text
subject=O=p11-12 lab, CN=p11-12 mesh intermediate
issuer=O=p11-12 lab, CN=p11-12 offline root
X509v3 Basic Constraints: critical
    CA:TRUE, pathlen:0
```

Leaves come from `openssl ca` with the workload intermediate as the CA. The
configuration and the helper that issues a leaf are these. The helper sets the
validity window with `-startdate` and `-enddate`, so a leaf can last one hour:

```ini
[ca]
default_ca = CA_default
[CA_default]
database = db/index.txt
new_certs_dir = db/certs
serial = db/serial
crlnumber = db/crlnumber
certificate = int-workload.crt
private_key = int-workload.key
default_md = sha256
policy = policy_any
unique_subject = no
copy_extensions = none
[policy_any]
commonName = optional
```

```bash
issue_leaf() { # name san lifetime-hours
  local n=$1 san=$2 h=$3
  openssl ecparam -name prime256v1 -genkey -noout -out "$n.key"
  openssl req -new -key "$n.key" -subj "/CN=$n" -out "$n.csr"
  printf 'subjectAltName=%s\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=critical,CA:false\n' "$san" > "$n.ext"
  openssl ca -batch -config int-ca.cnf -notext -in "$n.csr" -out "$n.crt" -startdate "$(date -u +%Y%m%d%H%M%SZ)" -enddate "$(date -u -d "+$h hours" +%Y%m%d%H%M%SZ)" -extfile "$n.ext"
}
issue_leaf catalog DNS:catalog.p11-12.test 1
issue_leaf outsider DNS:login.bank.example 1
```

**Step 2: leaves come from the workload intermediate, and a verifier checks
the constraints.**

```bash
openssl x509 -in catalog.crt -noout -subject -issuer -dates -ext subjectAltName
```

<!-- gate: output -->
```text
subject=CN=catalog
issuer=O=p11-12 lab, CN=p11-12 workload intermediate
notBefore=Dec 10 23:52:59 2026 GMT
notAfter=Dec 11 00:52:59 2026 GMT
X509v3 Subject Alternative Name: 
    DNS:catalog.p11-12.test
```

**Step 2a.** A verifier that trusts only the root accepts the leaf, with the
intermediate supplied as untrusted input.

```bash
openssl verify -CAfile root.crt -untrusted int-workload.crt catalog.crt
```

<!-- gate: output -->
```text
catalog.crt: OK
```

**Step 2b. This is a deliberate action.** The intermediate signed a name
outside its constraint. The verifier refuses it with error 47.

```bash
openssl x509 -in outsider.crt -noout -subject -ext subjectAltName
```

<!-- gate: output -->
```text
subject=CN=outsider
X509v3 Subject Alternative Name: 
    DNS:login.bank.example
```

```bash
openssl verify -CAfile root.crt -untrusted int-workload.crt outsider.crt
```

<!-- gate: output -->
```text
CN=outsider
error 47 at 0 depth lookup: permitted subtree violation
error outsider.crt: verification failed
```

**Step 3: revocation needs a CRL that every verifier fetches. Expiry needs
nothing.** The lab revokes the catalog leaf as `keyCompromise` and issues a
CRL that lasts one day. This is a deliberate action: the last two verifies
fail on purpose, one for the revoked leaf and one for an expired leaf.

```bash
openssl ca -config int-ca.cnf -revoke catalog.crt -crl_reason keyCompromise 2>&1 | tail -1
```

<!-- gate: output -->
```text
Database updated
```

```bash
openssl ca -config int-ca.cnf -gencrl -crldays 1 -out int-workload.crl 2>&1 | tail -1
```

<!-- gate: output -->
```text
Using configuration from int-ca.cnf
```

```bash
openssl crl -in int-workload.crl -noout -issuer -nextupdate
```

<!-- gate: output -->
```text
issuer=O=p11-12 lab, CN=p11-12 workload intermediate
nextUpdate=Dec 11 23:52:59 2026 GMT
```

```bash
openssl verify -crl_check -CRLfile int-workload.crl -CAfile root.crt -untrusted int-workload.crt catalog.crt
```

<!-- gate: output -->
```text
CN=catalog
error 23 at 0 depth lookup: certificate revoked
error catalog.crt: verification failed
```

Expiry needs no list. A short-lived leaf verifies now.

```bash
openssl verify -CAfile root.crt -untrusted int-workload.crt shortlived.crt
```

<!-- gate: output -->
```text
shortlived.crt: OK
```

The same leaf fails when the verifier checks two hours later.

```bash
openssl verify -attime $(( $(date +%s) + 7200 )) -CAfile root.crt -untrusted int-workload.crt shortlived.crt
```

<!-- gate: output -->
```text
CN=shortlived
error 10 at 0 depth lookup: certificate has expired
error shortlived.crt: verification failed
```

Kubernetes has no revocation for client certificates.
[05.01](../05-security/01-authn-authz-rbac.md) gives this one line, and issue
[kubernetes#18982](https://github.com/kubernetes/kubernetes/issues/18982) was
opened in December 2015 and is still open.

### Part 2: cert-manager on the workload intermediate

**Step 1: namespaces, labelled before anything runs in them.**

The script generates `namespaces.yaml` with the Pod Security labels set before
any workload exists. `p11-12-pki` carries the label trust-manager selects on
in Part 3, and `p11-12-mesh` is enrolled in the ambient mesh. Two namespaces
are `privileged`. `p11-12-spire-system` keeps `audit` and `warn` at
`restricted`, so the SPIRE install in Part 6 prints what it needed:

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p11-12-cert-manager
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-12-pki
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
    p11-12-trust: enabled
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-12-mesh
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
    istio.io/dataplane-mode: ambient
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-12-spire-server
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-12-spire-system
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
---
apiVersion: v1
kind: Namespace
metadata:
  name: istio-system
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: privileged
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: privileged
    pod-security.kubernetes.io/warn-version: v1.37
```

```bash
kubectl apply -f namespaces.yaml
```

<!-- gate: output -->
```text
namespace/p11-12-cert-manager created
namespace/p11-12-pki created
namespace/p11-12-mesh created
namespace/p11-12-spire-server created
namespace/p11-12-spire-system created
namespace/istio-system created
```

```bash
kubectl get ns -l 'pod-security.kubernetes.io/enforce' -L pod-security.kubernetes.io/enforce --no-headers | grep -E 'p11-12|istio-system' | awk '{print $1, $NF}'
```

<!-- gate: output -->
```text
istio-system privileged
p11-12-cert-manager restricted
p11-12-mesh restricted
p11-12-pki restricted
p11-12-spire-server restricted
p11-12-spire-system privileged
```

`p11-12-spire-system` is the one lab namespace below `restricted`. Its
exception is in the registry with a reason and an expiry date.

**Step 2: install cert-manager from the pinned chart, every image pinned by
digest.** The chart is pulled by its OCI digest, and the script checks that
digest against the pinned value.

```bash
pull_oci oci://quay.io/jetstack/charts/cert-manager "$CM_CHART_VERSION" "$CM_CHART_DIGEST"
```

<!-- gate: output -->
```text
Pulled: quay.io/jetstack/charts/cert-manager:v1.21.3
Digest: sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
digest matches the pinned value
```

The chart values pin every cert-manager image by digest. `crds.enabled`
installs the CRDs with the release, and `crds.keep: false` lets `helm
uninstall` remove them, which suits a lab that cleans up. In production leave
`keep: true`, because removing the CRDs deletes every Certificate:

```yaml
crds:
  enabled: true
  keep: false
global:
  leaderElection:
    namespace: p11-12-cert-manager
image:
  digest: sha256:9f4f96a33c7774cef24466fcd85031997531a03a8d117f151126baa8d1290dcc  # cert-manager-controller v1.21.3
webhook:
  image:
    digest: sha256:055ac8e9de6a0ba6763794838fe38944acc650f68ebe1b01dd8be079e580f458  # cert-manager-webhook v1.21.3
cainjector:
  image:
    digest: sha256:083d0e906f8eb44e255fe4ff817ae54e49f9ed82e22f1011bb4e9e4f4b8a641f  # cert-manager-cainjector v1.21.3
acmesolver:
  image:
    digest: sha256:c8c1225bb2fe8ab37a330b77f0d8c2ee6a41210fcb54fc07ca606ab9a022b8b7  # cert-manager-acmesolver v1.21.3
startupapicheck:
  image:
    digest: sha256:1c519d4afca1413d1e4ccd78bdc756184418ab55a34569a3b3de39d32f9974e1  # cert-manager-startupapicheck v1.21.3
```

```bash
helm install cert-manager "charts/cert-manager-$CM_CHART_VERSION.tgz" -n "$NS_CM" -f cm-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|NAMESPACE|REVISION):|has been deployed'
```

<!-- gate: output -->
```text
NAME: cert-manager
NAMESPACE: p11-12-cert-manager
STATUS: deployed
REVISION: 1
cert-manager v1.21.3 has been deployed successfully!
```

```bash
kubectl get pods -n "$NS_CM" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[bcdfghjklmnpqrstvwxz2456789]{8,10}-[bcdfghjklmnpqrstvwxz2456789]{5} / /'
```

<!-- gate: output -->
```text
cert-manager 1/1 Running
cert-manager-cainjector 1/1 Running
cert-manager-webhook 1/1 Running
```

```bash
cmctl check api --wait=2m
```

<!-- gate: output -->
```text
The cert-manager API is ready
```

**Step 3: the intermediate becomes a CA ClusterIssuer; the root never enters
the cluster.** The Secret holds the workload intermediate's certificate and
key. The root key stays with the Part 1 machine.

```bash
kubectl create secret tls p11-12-workload-ca -n "$NS_CM" --cert=int-workload.crt --key=int-workload.key
```

The ClusterIssuer is a CA issuer that signs with the Secret:

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p11-12-workload-ca
spec:
  ca:
    secretName: p11-12-workload-ca
```

```bash
kubectl apply -f issuer.yaml
```

<!-- gate: output -->
```text
clusterissuer.cert-manager.io/p11-12-workload-ca created
```

```bash
kubectl wait --for=condition=Ready clusterissuer/p11-12-workload-ca --timeout=60s
```

<!-- gate: output -->
```text
clusterissuer.cert-manager.io/p11-12-workload-ca condition met
```

**Step 4: a Certificate, one hour long, renewed 50 minutes before it ends.**
One hour is the shortest duration cert-manager accepts, and the default is 90
days. The minimum `renewBefore` is five minutes. See the
[Certificate reference](https://cert-manager.io/docs/usage/certificate/).

The Certificate asks for one hour and renews 50 minutes before the end. The
key is ECDSA and is replaced on every renewal (`rotationPolicy: Always`):

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: catalog
  namespace: p11-12-pki
spec:
  secretName: catalog-tls
  duration: 1h
  renewBefore: 50m
  dnsNames:
    - catalog.p11-12.test
  privateKey:
    algorithm: ECDSA
    size: 256
    rotationPolicy: Always
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-workload-ca
```

```bash
kubectl apply -f catalog-cert.yaml
```

<!-- gate: output -->
```text
certificate.cert-manager.io/catalog created
```

```bash
kubectl wait --for=condition=Ready certificate/catalog -n "$NS_PKI" --timeout=120s
```

<!-- gate: output -->
```text
certificate.cert-manager.io/catalog condition met
```

```bash
kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='revision={.status.revision} notAfter={.status.notAfter} renewalTime={.status.renewalTime}{"\n"}'
```

<!-- gate: output -->
```text
revision=1 notAfter=2026-12-11T00:53:20Z renewalTime=2026-12-11T00:03:20Z
```

The renewal time is ten minutes after issue: the Certificate was created at
23:53:20Z, and 50 minutes before its end is 00:03:20Z.

```bash
cmctl status certificate catalog -n "$NS_PKI" 2>&1 | sed -n '1,14p'
```

<!-- gate: output -->
```text
Name: catalog
Namespace: p11-12-pki
Created at: 2026-12-10T23:53:20Z
Conditions:
  Ready: True, Reason: Ready, Message: Certificate is up to date and has not expired
DNS Names:
- catalog.p11-12.test
Events:
  Type    Reason     Age   From                                       Message
  ----    ------     ----  ----                                       -------
  Normal  Issuing    0s    cert-manager-certificates-trigger          Issuing certificate as Secret does not exist
  Normal  Generated  0s    cert-manager-certificates-key-manager      Stored new private key in temporary Secret resource "catalog-pnrrb"
  Normal  Requested  0s    cert-manager-certificates-request-manager  Created new CertificateRequest resource "catalog-1"
  Normal  Issuing    0s    cert-manager-certificates-issuing          The certificate has been successfully issued
```

The events name the chain in order: the trigger, the key, the
CertificateRequest, then the issuance.

```bash
openssl x509 -in catalog-issued-1.pem -noout -serial -issuer -dates -ext subjectAltName
```

<!-- gate: output -->
```text
serial=6FB5803BA9A2C2BE45F2605E6A5B6BB28B3CC092
issuer=O=p11-12 lab, CN=p11-12 workload intermediate
notBefore=Dec 10 23:53:20 2026 GMT
notAfter=Dec 11 00:53:20 2026 GMT
X509v3 Subject Alternative Name: critical
    DNS:catalog.p11-12.test
```

```bash
openssl verify -CAfile root.crt -untrusted int-workload.crt catalog-issued-1.pem
```

<!-- gate: output -->
```text
catalog-issued-1.pem: OK
```

**Step 5: force a renewal, and watch the revision, the serial and the key
change.**

```bash
cmctl renew catalog -n "$NS_PKI"
```

<!-- gate: output -->
```text
Manually triggered issuance of Certificate p11-12-pki/catalog
```

```bash
kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='revision={.status.revision} notAfter={.status.notAfter}{"\n"}'
```

<!-- gate: output -->
```text
revision=2 notAfter=2026-12-11T00:53:20Z
```

```bash
for f in catalog-issued-1.pem catalog-issued-2.pem; do openssl x509 -in $f -noout -serial; done
```

<!-- gate: output -->
```text
serial=6FB5803BA9A2C2BE45F2605E6A5B6BB28B3CC092
serial=73AEA8C9C8DD24F1114649665851DCDE7EB11031
```

```bash
for f in catalog-issued-1.pem catalog-issued-2.pem; do openssl x509 -in $f -noout -pubkey | openssl sha256 | cut -c1-30; done
```

<!-- gate: output -->
```text
SHA2-256(stdin)= 5174a5752a49a
SHA2-256(stdin)= 5fc542c6b7e1e
```

The revision moved from 1 to 2. The serial and the key hash both changed.

**Step 6: the metrics an expiry alert reads.** The metrics come through the
API server proxy, so no port-forward is needed.

```bash
kubectl get --raw "/api/v1/namespaces/$NS_CM/services/cert-manager:9402/proxy/metrics" | grep -E '^certmanager_certificate_(ready_status|expiration_timestamp_seconds|renewal_timestamp_seconds)\{.*name="catalog"' | sed -E 's/issuer_group="[^"]*",//; s/issuer_kind="[^"]*",//'
```

<!-- gate: output -->
```text
certmanager_certificate_expiration_timestamp_seconds{issuer_name="p11-12-workload-ca",name="catalog",namespace="p11-12-pki"} 1.7969504e+09
certmanager_certificate_ready_status{condition="False",issuer_name="p11-12-workload-ca",name="catalog",namespace="p11-12-pki"} 0
certmanager_certificate_ready_status{condition="True",issuer_name="p11-12-workload-ca",name="catalog",namespace="p11-12-pki"} 1
certmanager_certificate_ready_status{condition="Unknown",issuer_name="p11-12-workload-ca",name="catalog",namespace="p11-12-pki"} 0
certmanager_certificate_renewal_timestamp_seconds{issuer_name="p11-12-workload-ca",name="catalog",namespace="p11-12-pki"} 1.7969474e+09
```

```bash
kubectl get --raw "/api/v1/namespaces/$NS_CM/services/cert-manager:9402/proxy/metrics" | awk -v now="$(date +%s)" '/^certmanager_certificate_expiration_timestamp_seconds\{.*name="catalog"/ {printf "catalog expires in %d minutes\n", ($NF - now) / 60}'
```

<!-- gate: output -->
```text
catalog expires in 59 minutes
```

**Step 7: deliberate. A Certificate whose issuer does not exist, debugged from
the object chain.** This is a deliberate action.

This Certificate names an issuer that does not exist:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: broken
  namespace: p11-12-pki
spec:
  secretName: broken-tls
  duration: 1h
  dnsNames:
    - broken.p11-12.test
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-missing
```

```bash
kubectl apply -f broken-cert.yaml
```

<!-- gate: output -->
```text
certificate.cert-manager.io/broken created
```

```bash
kubectl get certificate broken -n "$NS_PKI"
```

<!-- gate: output -->
```text
NAME     READY   SECRET       AGE
broken   False   broken-tls   4s
```

```bash
kubectl get certificaterequest -n "$NS_PKI" | awk 'NR == 1 || /broken/ {print $1, $2, $3, $4, $5}'
```

<!-- gate: output -->
```text
NAME APPROVED DENIED READY ISSUER
broken-1 True False p11-12-missing system:serviceaccount:p11-12-cert-manager:cert-manager
```

READY is empty for this request, so the next two values are the issuer and the
requester, shifted one column left.

```bash
kubectl get certificaterequest -n "$NS_PKI" -o jsonpath='{range .items[?(@.spec.issuerRef.name=="p11-12-missing")]}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}'
```

<!-- gate: output -->
```text
Referenced "ClusterIssuer" not found: clusterissuer.cert-manager.io "p11-12-missing" not found
```

The [troubleshooting guide](https://cert-manager.io/docs/faq/troubleshooting/)
follows the same chain and advises against starting with the verbose
controller logs.

**Step 7b: the fix points the Certificate at the issuer that exists.**

```bash
kubectl patch certificate broken -n "$NS_PKI" --type=merge -p '{"spec":{"issuerRef":{"name":"p11-12-workload-ca"}}}'
```

<!-- gate: output -->
```text
certificate.cert-manager.io/broken patched
```

```bash
kubectl wait --for=condition=Ready certificate/broken -n "$NS_PKI" --timeout=90s
```

<!-- gate: output -->
```text
certificate.cert-manager.io/broken condition met
```

**Step 8: deliberate. A name outside the constraint.** This is a deliberate
action. cert-manager issues the name, and the verifier refuses it.

This Certificate asks for a name outside the intermediate's constraint:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: outsider
  namespace: p11-12-pki
spec:
  secretName: outsider-tls
  duration: 1h
  dnsNames:
    - login.bank.example
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-workload-ca
```

```bash
kubectl apply -f outsider-cert.yaml
```

<!-- gate: output -->
```text
certificate.cert-manager.io/outsider created
```

```bash
kubectl wait --for=condition=Ready certificate/outsider -n "$NS_PKI" --timeout=90s
```

<!-- gate: output -->
```text
certificate.cert-manager.io/outsider condition met
```

```bash
openssl verify -CAfile root.crt -untrusted int-workload.crt outsider-issued.pem
```

<!-- gate: output -->
```text
error 47 at 0 depth lookup: permitted subtree violation
error outsider-issued.pem: verification failed
```

cert-manager signed the outside name, so the Certificate reports Ready. The
constraint held only where a verifier enforced it.

### Part 3: trust-manager distributes roots to labelled namespaces

The earlier parts issued leaves from an intermediate. A verifier also needs to
know which roots it trusts, and that list has to reach every namespace that
checks certificates. trust-manager, a cert-manager project, reads roots from
one place and writes them into ConfigMaps in the namespaces you pick. It does
this from a cluster-scoped `Bundle`.

The lab installs trust-manager v0.26.0 from its chart, pulled by the digest
the script pins, so the chart bytes are the ones it checked.

The chart also decides which public CA package the default Bundle uses, and
that choice has a history. An incident led to an emergency distrust of a CA
that had signed intermediates whose keys could be recovered. The package tags
that fix it are `20250419-deb13u1.0` and newer. The v0.26.0 chart installs
`trust-pkg-debian-trixie` at `20250419-deb13u1.1` by default. Charts v0.25.0
and earlier install an affected package. The trust-manager documentation
covers this: https://cert-manager.io/docs/trust/trust-manager/

A Bundle moves trust anchors. It is not a revocation channel. Removing a root
from a Bundle changes what the synced namespaces trust from then on. It tells
no verifier that certificates already issued under that root are revoked.
Revocation needs a CRL that verifiers fetch, or certificates short enough to
expire first.

**Step 1: install trust-manager from the pinned chart**

The pull helper checks the chart against `$TM_CHART_DIGEST`, the digest the
script pins.

```bash
pull_oci oci://quay.io/jetstack/charts/trust-manager "$TM_CHART_VERSION" "$TM_CHART_DIGEST"
```

<!-- gate: output -->
```text
Pulled: quay.io/jetstack/charts/trust-manager:v0.26.0
Digest: sha256:946c6e52f0a6e251c81102de83ffc6e0b11446193bed8670d4cdbfd3cecbc2e8
digest matches the pinned value
```

The values file pins the trust-manager image and the default package image by
digest, and sets the namespace that holds the sources of trust:

```yaml
image:
  digest: sha256:783afe31d39f122a811b96ac3aedab9f358488088df21622ae5b057b4a38b5c2  # trust-manager v0.26.0
defaultPackageImage:
  digest: sha256:477cc69ef6a026b90a6d67d4ac7114735c5f66edf1cc97e68b9da599adf231af  # trust-pkg-debian-trixie 20250419-deb13u1.1
app:
  trust:
    namespace: p11-12-cert-manager
```

Install the chart into the cert-manager namespace, `$NS_CM`.

```bash
helm install trust-manager "charts/trust-manager-$TM_CHART_VERSION.tgz" -n "$NS_CM" -f tm-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION):|deployed successfully'
```

<!-- gate: output -->
```text
NAME: trust-manager
STATUS: deployed
REVISION: 1
trust-manager v0.26.0 has been deployed successfully!
```

**Step 2: a Bundle whose source is a ConfigMap holding the root**

The root certificate goes into a ConfigMap in the trust-manager namespace. The
Bundle names that ConfigMap as its source.

```bash
kubectl create configmap p11-12-root -n "$NS_CM" --from-file=root.pem=root.crt
```

```yaml
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-roots
spec:
  sources:
    - configMap:
        name: p11-12-root
        key: root.pem
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
```

```bash
kubectl apply -f bundle.yaml
```

<!-- gate: output -->
```text
bundle.trust.cert-manager.io/p11-12-roots created
```

Check the Bundle's status. `SYNCED` should read `True`.

```bash
kubectl get bundle p11-12-roots
```

<!-- gate: output -->
```text
NAME           CONFIGMAP TARGET   SECRET TARGET   SYNCED   REASON   AGE
p11-12-roots   ca-bundle.pem                      True     Synced   0s
```

The target ConfigMap lands in `p11-12-pki`, the namespace that carries the
label `p11-12-trust: enabled`. Count the certificates in it.

```bash
kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
```

<!-- gate: output -->
```text
1
```

**Step 3. This is a deliberate action.** The namespace without the label gets
nothing. `p11-12-mesh` exists, but it does not carry the label, so the Bundle
does not write there, and the command below must fail.

```bash
kubectl get configmap p11-12-roots -n "$NS_MESH"
```

<!-- gate: output -->
```text
Error from server (NotFound): configmaps "p11-12-roots" not found
```

The missing ConfigMap is the result we want. A namespace gets roots only when
someone labels it. The upstream page adds a warning: a Bundle with an empty
`namespaceSelector` syncs to every namespace, so the selector is what limits
it ([trust-manager](https://cert-manager.io/docs/trust/trust-manager/)).

**Step 4: a second root joins the source, as in a root rotation, and the
target follows**

A root rotation adds the new root beside the old one. The lab makes a second
self-signed root, `root2.crt`, and puts it in the source ConfigMap as a second
key.

```bash
kubectl create configmap p11-12-root -n "$NS_CM" --from-file=root.pem=root.crt --from-file=next-root.pem=root2.crt --dry-run=client -o yaml | kubectl replace -f -
```

<!-- gate: output -->
```text
configmap/p11-12-root replaced
```

The Bundle now takes every key of that ConfigMap, with `includeAllKeys`. The
lab applies it again from `bundle2.yaml`, and prints nothing for the apply.

```yaml
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-roots
spec:
  sources:
    - configMap:
        name: p11-12-root
        includeAllKeys: true
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
```

```bash
kubectl apply -f bundle2.yaml
```

```bash
kubectl get configmap p11-12-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
```

<!-- gate: output -->
```text
2
```

The target holds two roots. Remove the old one only after every verifier
trusts the new one.

**Step 5: the default public CA package, and how old the package is**

A Bundle can also take the default public CA package instead of a ConfigMap.
This Bundle writes that package into `p11-12-pki`.

```yaml
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: p11-12-public-roots
spec:
  sources:
    - useDefaultCAs: true
  target:
    configMap:
      key: ca-bundle.pem
    namespaceSelector:
      matchLabels:
        p11-12-trust: enabled
```

```bash
kubectl apply -f bundle-public.yaml
```

```bash
kubectl get configmap p11-12-public-roots -n "$NS_PKI" -o jsonpath='{.data.ca-bundle\.pem}' | grep -c 'BEGIN CERTIFICATE'
```

<!-- gate: output -->
```text
148
```

That is 148 public roots. Check which package the trust-manager pod used to
build them.

```bash
kubectl get pods -n "$NS_CM" -l app.kubernetes.io/name=trust-manager -o jsonpath='{.items[0].spec.initContainers[0].image}{"\n"}' | sed -E 's/@sha256:[0-9a-f]+//'
```

<!-- gate: output -->
```text
quay.io/jetstack/trust-pkg-debian-trixie
```

The `sed` strips the digest, so this output shows the package name and not its
tag, and the lab did not read the tag. The tag, not the name, tells you how
old the package is, and the pinned digest in `tm-values.yaml` carries a
comment that names it (`20250419-deb13u1.1`). Read it at each upgrade.

### Part 4: ACME with HTTP-01, against Pebble

cert-manager can get a certificate from any ACME server. Here the server is
Pebble, the Let's Encrypt test server, run in the cluster as a restricted
Deployment. Pebble issues from its own test roots. No public CA is contacted.

The ACME challenge types are the proof a client gives that it controls a name.
HTTP-01 works on port 80 and cannot issue wildcards. DNS-01 can issue
wildcards but needs a DNS API. TLS-ALPN-01 uses port 443 and cannot validate
wildcards. The Let's Encrypt summary is here:
https://letsencrypt.org/docs/challenge-types/

cert-manager's HTTP-01 solver is described here:
https://cert-manager.io/docs/configuration/acme/http01/

DNS-01 providers and their support are described here:
https://cert-manager.io/docs/configuration/acme/dns01/

The ACME issuer is not a fit for everything. An ACME issuer cannot serve
istio-csr, because istio-csr needs an issuer that accepts arbitrary SANs. See
https://cert-manager.io/docs/usage/istio-csr/

**Step 1: Pebble, the Let's Encrypt test server, as a restricted Deployment**

Pebble needs a TLS certificate that cert-manager trusts. The lab makes a
self-signed one for the Service name, valid for two days, and keeps it in a
Secret. The same file goes to the ClusterIssuer as its `caBundle` in step 2.

```bash
kubectl create secret tls pebble-tls -n "$NS_PKI" --cert=pebble.crt --key=pebble.key
```

The manifest has four objects: a ServiceAccount, the Pebble configuration, the
Deployment, and a Service that exposes port 14000 (the ACME directory) and
port 15000 (Pebble's management port). The configuration sets a certificate
profile with `validityPeriod` 7776000 seconds, which is 90 days.
`PEBBLE_VA_NOSLEEP` removes Pebble's artificial sleeps, and
`PEBBLE_WFE_NONCEREJECT` set to 0 turns off its deliberate rejection of valid
nonces, which is 5% by default ([Pebble
README](https://github.com/letsencrypt/pebble)).

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pebble
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pebble-config
  namespace: p11-12-pki
data:
  pebble-config.json: |
    {
      "pebble": {
        "listenAddress": "0.0.0.0:14000",
        "managementListenAddress": "0.0.0.0:15000",
        "certificate": "/etc/pebble-tls/tls.crt",
        "privateKey": "/etc/pebble-tls/tls.key",
        "httpPort": 80,
        "tlsPort": 443,
        "ocspResponderURL": "",
        "externalAccountBindingRequired": false,
        "retryAfter": {"authz": 3, "order": 5},
        "keyAlgorithm": "ecdsa",
        "profiles": {
          "default": {"description": "the default profile", "validityPeriod": 7776000}
        }
      }
    }
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pebble
  namespace: p11-12-pki
  labels:
    app.kubernetes.io/name: pebble
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: pebble
  template:
    metadata:
      labels:
        app.kubernetes.io/name: pebble
    spec:
      serviceAccountName: pebble
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pebble
          image: ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef  # pebble 2.10.3
          args: ["-config", "/etc/pebble/pebble-config.json"]
          env:
            - name: PEBBLE_VA_NOSLEEP
              value: "1"
            - name: PEBBLE_WFE_NONCEREJECT
              value: "0"
          ports:
            - name: acme
              containerPort: 14000
            - name: management
              containerPort: 15000
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: config
              mountPath: /etc/pebble
              readOnly: true
            - name: tls
              mountPath: /etc/pebble-tls
              readOnly: true
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: config
          configMap:
            name: pebble-config
        - name: tls
          secret:
            secretName: pebble-tls
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: pebble
  namespace: p11-12-pki
spec:
  selector:
    app.kubernetes.io/name: pebble
  ports:
    - name: acme
      port: 14000
      targetPort: acme
    - name: management
      port: 15000
      targetPort: management
```

```bash
kubectl apply -f pebble.yaml
```

<!-- gate: output -->
```text
serviceaccount/pebble created
configmap/pebble-config created
deployment.apps/pebble created
service/pebble created
```

```bash
kubectl rollout status deployment/pebble -n "$NS_PKI" --timeout=120s
```

<!-- gate: output -->
```text
Waiting for deployment "pebble" rollout to finish: 0 of 1 updated replicas are available...
deployment "pebble" successfully rolled out
```

**Step 2: an ACME ClusterIssuer that solves HTTP-01 challenges**

The ClusterIssuer points at Pebble's directory URL. Its `caBundle` holds the
certificate Pebble serves, so cert-manager can verify the server. The solver
asks for a ClusterIP Service. The lab has no ingress controller, and step 3
shows how Pebble reaches the solver without one. The script writes the file
with an unquoted heredoc so the shell fills in the `caBundle` from
`pebble.crt`:

```bash
cat > acme-issuer.yaml <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p11-12-pebble
spec:
  acme:
    server: https://pebble.p11-12-pki.svc:14000/dir
    caBundle: $(base64 < pebble.crt | tr -d '\n')
    privateKeySecretRef:
      name: p11-12-pebble-account
    solvers:
      - http01:
          ingress:
            serviceType: ClusterIP
YAML
```

```bash
kubectl apply -f acme-issuer.yaml
```

<!-- gate: output -->
```text
clusterissuer.cert-manager.io/p11-12-pebble created
```

Wait for the issuer to register an account with Pebble.

```bash
kubectl wait --for=condition=Ready clusterissuer/p11-12-pebble --timeout=90s
```

<!-- gate: output -->
```text
clusterissuer.cert-manager.io/p11-12-pebble condition met
```

The issuer now holds an ACME account. Its URI shows the account path on
Pebble.

```bash
kubectl get clusterissuer p11-12-pebble -o jsonpath='{.status.acme.uri}{"\n"}' | sed 's#/[0-9a-f-]*$#/<account>#'
```

<!-- gate: output -->
```text
https://pebble.p11-12-pki.svc:14000/my-account/<account>
```

**Step 3: a Certificate for a name that Pebble can reach and validate**

The Certificate asks for `shop.p11-12-pki.svc.cluster.local`. The solver Pod
gets a random name, so the lab gives the challenge a stable one: a Service
named `shop` that selects the solver Pod by its label and answers on port 80.
Pebble resolves the name with the cluster DNS and fetches the token from the
solver.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: shop
  namespace: p11-12-pki
spec:
  selector:
    acme.cert-manager.io/http01-solver: "true"
  ports:
    - name: http
      port: 80
      targetPort: 8089
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: shop
  namespace: p11-12-pki
spec:
  secretName: shop-tls
  dnsNames:
    - shop.p11-12-pki.svc.cluster.local
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-pebble
```

The Certificate sets no `duration`.

```bash
kubectl apply -f shop.yaml
```

<!-- gate: output -->
```text
service/shop created
certificate.cert-manager.io/shop created
```

**Step 4: while the challenge is open, the objects cert-manager made for it**

The Challenge is pending while cert-manager runs its self check, and again
while Pebble validates the name. cert-manager creates a temporary solver Pod,
Service and Ingress for it, and labels them
`acme.cert-manager.io/http01-solver=true`. The `sed` in each command replaces
the random parts of the names.

```bash
kubectl get challenge -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/'
```

<!-- gate: output -->
```text
NAME                           STATE     DOMAIN                              AGE
shop-<n>-<n>-3567253989   pending   shop.p11-12-pki.svc.cluster.local   1s
```

```bash
kubectl get pods,svc,ingress -n "$NS_PKI" -l acme.cert-manager.io/http01-solver=true --no-headers 2>&1 | awk '{print $1}' | sed -E 's/cm-acme-http-solver-[a-z0-9]+/cm-acme-http-solver-<id>/'
```

<!-- gate: output -->
```text
pod/cm-acme-http-solver-<id>
service/cm-acme-http-solver-<id>
ingress.networking.k8s.io/cm-acme-http-solver-<id>
```

These objects are cert-manager's, not ours. They exist only while the
challenge is open. Do not write them by hand.

**Step 5: the Order, the challenge types Pebble offered, and the certificate**

The Order is the ACME-side record of the request. Its state is `valid` once
Pebble accepts the proof.

```bash
kubectl get order -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/' | awk '{print $1, $2}'
```

<!-- gate: output -->
```text
NAME STATE
shop-<n>-<n> valid
```

The Order also lists the challenge types Pebble offered for the name. The
solver used HTTP-01, but Pebble offered all five.

```bash
kubectl get order -n "$NS_PKI" -o json | jq -c '.items[0].status | {state, offered: [.authorizations[].challenges[].type]}'
```

<!-- gate: output -->
```text
{"state":"valid","offered":["dns-persist-01","http-01","dns-01","dns-account-01","tls-alpn-01"]}
```

The Certificate becomes Ready once the Order is valid.

```bash
kubectl wait --for=condition=Ready certificate/shop -n "$NS_PKI" --timeout=10s
```

<!-- gate: output -->
```text
certificate.cert-manager.io/shop condition met
```

Read the issued leaf. The issuer is Pebble's intermediate CA, and the SAN is
the name we asked for.

```bash
openssl x509 -in shop-issued.pem -noout -issuer -ext subjectAltName | sed -E 's/(Pebble Intermediate CA) [0-9a-f]+/\1 <id>/'
```

<!-- gate: output -->
```text
issuer=CN=Pebble Intermediate CA <id>
X509v3 Subject Alternative Name: critical
    DNS:shop.p11-12-pki.svc.cluster.local
```

```bash
openssl x509 -in shop-issued.pem -noout -startdate -enddate
```

<!-- gate: output -->
```text
notBefore=Dec 10 23:54:09 2026 GMT
notAfter=Mar 10 23:54:08 2027 GMT
```

The validity runs from Dec 10 2026 to Mar 10 2027, about 90 days. That is the
`validityPeriod` in the lab's Pebble configuration, not a value the
Certificate asked for. Pebble is a test server. The chain leads to a test root
that no browser or verifier trusts, and this lab never asks a public CA for
anything.

**A challenge that fails**

The steps above all passed. Steps 5a to 5g run the same flow with two
deliberate faults. They come from a second script,
[labs/11-12-teach.sh](../examples/security-lab/labs/11-12-teach.sh), which ran
on its own one-node kind cluster with the same cert-manager and Pebble pins.
The commands use its variables, such as `$NS` for `p11-12-acme`. Its `scrub`
helper replaces challenge tokens, IP addresses and the generated number
suffixes of object names in what is printed.

cert-manager handles a challenge in a fixed order. It creates the solver and
presents the challenge. It then runs a self check, a GET request from the
cert-manager controller to the solver's name. Only when the self check passes
does it ask the ACME server to validate the name \[[18]\]. A failing self check
is retried every 10 seconds, with no limit, until the problem is fixed or the
Order is deleted \[[18]\].

**Step 5a: cert-manager and Pebble, with default-deny.** The script creates
the two namespaces, both `restricted`, and installs cert-manager as in Part 2.
Then `p11-12-acme` gets a default-deny NetworkPolicy and the rules Pebble
needs: cert-manager may call it on 14000, and it may resolve names and reach
solver Pods on 8089. Nothing admits traffic to the solver Pods yet. This is
`netpol.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p11-12-acme
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pebble
  namespace: p11-12-acme
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: pebble
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-12-cert-manager
      ports:
        - port: 14000
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - port: 53
          protocol: UDP
        - port: 53
          protocol: TCP
    - to:
        - podSelector:
            matchLabels:
              acme.cert-manager.io/http01-solver: "true"
      ports:
        - port: 8089
```

```bash
kubectl apply -f netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/pebble created
```

`pebble.yaml` and `acme-issuer.yaml` are the files of steps 1 and 2 with
`p11-12-acme` in place of `p11-12-pki`, and the script applies them the same
way. Pebble is the only ACME server the script configures:

```bash
kubectl get clusterissuers,issuers -A -o json | jq -r '.items[] | .spec.acme.server // empty'
```

<!-- gate: output -->
```text
https://pebble.p11-12-acme.svc:14000/dir
```

**Step 5b. This is a deliberate action.** Nothing may reach the solver, so the
self check cannot succeed. This is `shop.yaml` for the new namespace:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: shop
  namespace: p11-12-acme
spec:
  selector:
    acme.cert-manager.io/http01-solver: "true"
  ports:
    - name: http
      port: 80
      targetPort: 8089
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: shop
  namespace: p11-12-acme
spec:
  secretName: shop-tls
  dnsNames:
    - shop.p11-12-acme.svc.cluster.local
  privateKey:
    algorithm: ECDSA
    size: 256
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-pebble
```

```bash
kubectl apply -f shop.yaml
```

<!-- gate: output -->
```text
service/shop created
certificate.cert-manager.io/shop created
```

Read the chain from the top: the Certificate, the CertificateRequest, the
Order and the Challenge.

```bash
kubectl get certificate shop -n "$NS" -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
```

<!-- gate: output -->
```text
Issuing=True DoesNotExist: Issuing certificate as Secret does not exist
Ready=False DoesNotExist: Issuing certificate as Secret does not exist
```

```bash
kubectl get certificaterequest -n "$NS" -o json | jq -r '.items[].status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
```

<!-- gate: output -->
```text
Approved=True cert-manager.io: Certificate request has been approved by cert-manager.io
Ready=False Pending: Waiting on certificate issuance from order p11-12-acme/shop-<n>: "pending"
```

```bash
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state) reason=\(.status.reason // "-")"' | scrub
```

<!-- gate: output -->
```text
shop-<n> state=pending reason=-
```

```bash
kubectl get challenge -n "$NS" -o json | jq -r '.items[].status | "state=\(.state) presented=\(.presented) processing=\(.processing)\nreason: \(.reason)"' | scrub
```

<!-- gate: output -->
```text
state=pending presented=true processing=true
reason: Waiting for HTTP-01 challenge propagation: failed to perform self check GET request 'http://shop.p11-12-acme.svc.cluster.local/.well-known/acme-challenge/<token>': Get "http://shop.p11-12-acme.svc.cluster.local/.well-known/acme-challenge/<token>": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
```

Nothing has failed yet. The Certificate says it is issuing, the
CertificateRequest waits on the Order, and the Order is pending. Only the
Challenge says why. The self check request timed out, because nothing reached
the solver. Read the Challenge first.

**Step 5c. This is a deliberate action.** A policy now admits the
cert-manager namespace to the solver, and nothing else. Pebble is still
blocked. This is `solver-netpol.yaml`:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: acme-solver
  namespace: p11-12-acme
spec:
  podSelector:
    matchLabels:
      acme.cert-manager.io/http01-solver: "true"
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-12-cert-manager
      ports:
        - port: 8089
```

```bash
kubectl apply -f solver-netpol.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/acme-solver created
```

```bash
kubectl get certificate shop -n "$NS" -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
```

<!-- gate: output -->
```text
Issuing=False Failed: The certificate request has failed to complete and will be retried: Failed to wait for order resource "shop-<n>" to become ready: order is in "invalid" state: 
Ready=False DoesNotExist: Issuing certificate as Secret does not exist
```

```bash
kubectl get certificaterequest -n "$NS" -o json | jq -r '.items[].status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
```

<!-- gate: output -->
```text
Approved=True cert-manager.io: Certificate request has been approved by cert-manager.io
Ready=False Failed: Failed to wait for order resource "shop-<n>" to become ready: order is in "invalid" state: 
```

```bash
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state) reason=\(.status.reason // "-")"' | scrub
```

<!-- gate: output -->
```text
shop-<n> state=invalid reason=-
```

The Order is invalid, and its reason is empty. The Challenge gives the cause:

```bash
kubectl get challenge -n "$NS" -o json | jq -r '.items[].status | "state=\(.state) presented=\(.presented) processing=\(.processing)\nreason: \(.reason)"' | scrub
```

<!-- gate: output -->
```text
state=invalid presented=false processing=false
reason: Error accepting authorization: acme: authorization error for shop.p11-12-acme.svc.cluster.local: 400 urn:ietf:params:acme:error:connection: Get "http://shop.p11-12-acme.svc.cluster.local:80/.well-known/acme-challenge/<token>": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
```

The self check passed, so cert-manager reached the solver. That does not prove
the CA can reach it. Pebble's connection to the solver on port 80 timed out,
and the Challenge was rejected with a 400. Both flags read false because the
Challenge is finished: cert-manager removes the solver and resets them.

**Step 5d: what Pebble saw, and when cert-manager will try again.** Pebble's
log shows three concurrent validation attempts, then the authorization and the
Order set to invalid:

```bash
kubectl logs -n "$NS" deployment/pebble | grep -E 'Attempting to validate|set INVALID' | sed -E 's/^Pebble [0-9\/]+ [0-9:]+ //; s/(authz|order|challenge) [A-Za-z0-9_-]{16,}/\1 <id>/g' | scrub | sort | uniq -c
```

<!-- gate: output -->
```text
      3 Attempting to validate w/ HTTP: http://shop.p11-12-acme.svc.cluster.local:80/.well-known/acme-challenge/<token>
      1 authz <id> set INVALID by completed challenge <id>
      1 order <id> set INVALID by invalid authz <id>
```

The Certificate keeps a record of the failure:

```bash
kubectl get certificate shop -n "$NS" -o json | jq -c '.status | {failedIssuanceAttempts, lastFailureTime}'
```

<!-- gate: output -->
```text
{"failedIssuanceAttempts":1,"lastFailureTime":"2026-12-22T22:34:39Z"}
```

The failed Order is not retried. After a failed issuance, cert-manager waits
before it tries again with a new request. The delay grows exponentially, from
1 hour up to 32 hours by default \[[21]\]. cert-manager works it out from the
count and the time above.

**Step 5e: the fix admits the ACME server too.** `solver-fix.yaml` is a merge
patch. A merge patch replaces the whole `ingress` list, so it names
cert-manager again beside Pebble:

```yaml
spec:
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p11-12-cert-manager
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: pebble
      ports:
        - port: 8089
```

```bash
kubectl patch networkpolicy acme-solver -n "$NS" --type=merge --patch-file solver-fix.yaml
```

<!-- gate: output -->
```text
networkpolicy.networking.k8s.io/acme-solver patched
```

Sixty seconds later the Certificate is still False and the Order is still
invalid. A better policy does not revive a failed Order:

```bash
sleep 60
kubectl get certificate shop -n "$NS" --no-headers | awk '{print $1, $2}'
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state)"' | scrub
```

<!-- gate: output -->
```text
shop False
shop-<n> state=invalid
```

`cmctl renew` starts issuance now, without waiting out the backoff [21]:

```bash
cmctl renew shop -n "$NS"
kubectl wait --for=condition=Ready certificate/shop -n "$NS" --timeout=180s
```

<!-- gate: output -->
```text
Manually triggered issuance of Certificate p11-12-acme/shop
certificate.cert-manager.io/shop condition met
```

**Step 5f: the chain after the fix.**

```bash
kubectl get certificate shop -n "$NS" -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
```

<!-- gate: output -->
```text
Ready=True Ready: Certificate is up to date and has not expired
```

```bash
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state) reason=\(.status.reason // "-")"' | scrub
```

<!-- gate: output -->
```text
shop-<n> state=valid reason=-
```

A valid Order has its Challenges deleted, so the Challenge read printed
nothing. The script then reads the leaf from the `shop-tls` Secret into
`shop.pem`. The issuer is Pebble's intermediate:

```bash
openssl x509 -in shop.pem -noout -issuer -ext subjectAltName | sed -E 's/(Pebble Intermediate CA) [0-9a-f]+/\1 <id>/'
```

<!-- gate: output -->
```text
issuer=CN=Pebble Intermediate CA <id>
X509v3 Subject Alternative Name: critical
    DNS:shop.p11-12-acme.svc.cluster.local
```

The failure counters are cleared:

```bash
kubectl get certificate shop -n "$NS" -o json | jq -c '.status | {revision, failedIssuanceAttempts, lastFailureTime}'
```

<!-- gate: output -->
```text
{"revision":1,"failedIssuanceAttempts":null,"lastFailureTime":null}
```

**Reading the failure.** Both faults leave the Certificate False. The
Challenge tells them apart.

| Challenge state | Reason says | Look at |
|---|---|---|
| `pending` | self check failed | the route from cert-manager to the solver |
| `invalid` | ACME `...:connection` | the CA's route to the solver |

If a pending Challenge shows `presented` false, cert-manager has not finished
creating the solver. If the attempt failed, the reason holds that error, so check admission and quota in
the namespace before the network.

For a pending Challenge, check the NetworkPolicy, the `ingressClassName`
\[[20]\] and DNS. The recorded run broke only the NetworkPolicy. Deleting the
Challenge of a failed Order does nothing \[[19]\]. Fix the route first, then run
`cmctl renew` to skip the wait.

### Part 5: a signer for PodCertificateRequest

Part 3 and Part 4 handled certificates that cert-manager issues. Kubernetes
1.37 adds a second route: a Pod asks for a certificate for itself through a
projected volume, and the request is answered by a signer. A
PodCertificateRequest has no approval phase, so the signer either issues or
denies directly. The signer chooses the lifetime, within the limits the API
sets.

Upstream, the picture has three gaps. Kubernetes ships no Pod Certificate
signer in core yet, so a third-party signer must be installed. Signer names
that begin with `kubernetes.io` are reserved for the project. The API defaults
`maxExpirationSeconds` to 86400, rejects values under 3600, and caps them at
7862400, which is 91 days. The Kubernetes blog describes the feature:
https://kubernetes.io/blog/2026/08/28/kubernetes-v1-37-pod-certificates-and-cluster-trust-bundles/

The API reference lists the request fields, the allowed key types, and the
status fields the signer writes:
https://kubernetes.io/docs/reference/kubernetes-api/certificates/pod-certificate-request-v1/

The signer in this lab is shell and `openssl`. It is a teaching signer, not a
product. It signs with the workload intermediate's key, which sits in a file
on the runner. A real signer needs its CA key in an HSM or a KMS, so the key
never sits on a disk the signer can read. The sequence diagram under
"Diagrams" shows where the signer sits between the kubelet and the API server.

**Step 1: the signer is a ServiceAccount that may sign for one signer name and
nothing else**

The signer is the ServiceAccount `pcr-signer`. Its ClusterRole lets it read
the requests, update their status, and sign for `lab.example.com/p11-12` and
no other signer name. A Role lets it read one ConfigMap, the policy. The same
apply creates the two workload ServiceAccounts, `payments` and `intruder`, and
the policy, which lists the one ServiceAccount the signer may serve as
`namespace/name`.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pcr-signer
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: payments
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: intruder
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-12-pcr-signer
rules:
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests/status"]
    verbs: ["update"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["signers"]
    resourceNames: ["lab.example.com/p11-12"]
    verbs: ["sign"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-12-pcr-signer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p11-12-pcr-signer
subjects:
  - kind: ServiceAccount
    name: pcr-signer
    namespace: p11-12-pki
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["pcr-signer-policy"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: pcr-signer-policy
subjects:
  - kind: ServiceAccount
    name: pcr-signer
    namespace: p11-12-pki
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pcr-signer-policy
  namespace: p11-12-pki
data:
  allowed: |
    p11-12-pki/payments
```

```bash
kubectl apply -f signer-rbac.yaml
```

<!-- gate: output -->
```text
serviceaccount/pcr-signer created
serviceaccount/payments created
serviceaccount/intruder created
clusterrole.rbac.authorization.k8s.io/p11-12-pcr-signer created
clusterrolebinding.rbac.authorization.k8s.io/p11-12-pcr-signer created
role.rbac.authorization.k8s.io/pcr-signer-policy created
rolebinding.rbac.authorization.k8s.io/pcr-signer-policy created
configmap/pcr-signer-policy created
```

Ask the API server whether the signer may sign for its own signer name. The
`sar` helper in the lab writes a SubjectAccessReview for the signer's
ServiceAccount to `sar.yaml` and sends it with `kubectl create -f sar.yaml -o
jsonpath='{.status.allowed}'`. A review is a question, not a stored object, so
it is created and never applied. `$SIGNER_AS` is
`system:serviceaccount:p11-12-pki:pcr-signer`. The helper takes the signer name
as `$1`, the verb as `$2` and the resource as `$3`:

```text
# sar.yaml: apiVersion authorization.k8s.io/v1, kind SubjectAccessReview.
# A fragment: the spec of the object, without its two type lines.
spec:
  user: $SIGNER_AS
  resourceAttributes:
    group: certificates.k8s.io
    resource: $3
    verb: $2
    name: $1
```

The first call asks about the signer name the role names:

```bash
sar lab.example.com/p11-12 sign signers
```

<!-- gate: output -->
```text
true
```

**Step 1b. This is a deliberate action.** The same ServiceAccount asks to sign
for another signer name, `lab.example.com/other`, which its role never names.
The answer must be no.

```bash
sar lab.example.com/other sign signers
```

<!-- gate: output -->
```text
false
```

RBAC answers the question for the name. The signer code does not have to
remember it. The upstream rule is that the signer needs `update` on
`podcertificaterequests/status` and `sign` on `signers` with the signer name
as `resourceName`, or `domain/*` ([signing
requests](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)).

**Step 2: a trust bundle linked to the signer, and two Pods that ask for a
certificate**

A ClusterTrustBundle carries the signer's root to workloads. Its name is the
signer name with the slash turned into a colon, then a name of our choosing.
The `trustBundle` field holds the lab root, the contents of `root.crt`. The
script builds the file with `printf` and appends the root, indented four
spaces. The block below is the result, with a placeholder where the PEM text
goes.

```text
# ctb.yaml: apiVersion certificates.k8s.io/v1, kind ClusterTrustBundle.
# A fragment: the metadata and spec of the object, without its two type lines.
metadata:
  name: lab.example.com:p11-12:root
spec:
  signerName: lab.example.com/p11-12
  trustBundle: |
    <the PEM text of root.crt, indented four spaces>
```

```bash
kubectl apply -f ctb.yaml
```

<!-- gate: output -->
```text
clustertrustbundle.certificates.k8s.io/lab.example.com:p11-12:root created
```

Two Pods ask for a certificate. Each mounts a projected `podCertificate`
source, and the kubelet files a PodCertificateRequest for each one. The
`payments` Pod is on the policy list. The `intruder` Pod is not, and its
denial in step 3 is deliberate. Each Pod also mounts the ClusterTrustBundle,
so the workload can check the chain it is given. Both Pods carry the baseline,
and they use the same busybox digest as
[05.01](../05-security/01-authn-authz-rbac.md).

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: payments
  namespace: p11-12-pki
spec:
  serviceAccountName: payments
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, same digest as 05.01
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
        - name: identity
          mountPath: /var/run/identity
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: identity
      projected:
        sources:
          - podCertificate:
              signerName: lab.example.com/p11-12
              keyType: ECDSAP256
              maxExpirationSeconds: 3600
              credentialBundlePath: credentialbundle.pem
          - clusterTrustBundle:
              signerName: lab.example.com/p11-12
              labelSelector:
                matchLabels: {}
              path: ca.pem
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Pod
metadata:
  name: intruder
  namespace: p11-12-pki
spec:
  serviceAccountName: intruder
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, same digest as 05.01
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
        - name: identity
          mountPath: /var/run/identity
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: identity
      projected:
        sources:
          - podCertificate:
              signerName: lab.example.com/p11-12
              keyType: ECDSAP256
              maxExpirationSeconds: 3600
              credentialBundlePath: credentialbundle.pem
          - clusterTrustBundle:
              signerName: lab.example.com/p11-12
              labelSelector:
                matchLabels: {}
              path: ca.pem
    - name: tmp
      emptyDir: {}
```

```bash
kubectl apply -f pcr-pods.yaml
```

<!-- gate: output -->
```text
pod/payments created
pod/intruder created
```

**Step 3: the signer answered both; one request was issued and one denied**

This is a deliberate action: the signer denies the intruder's request, and
the intruder's Pod stays in `ContainerCreating`.

The signer runs from the runner shell, not as a Pod. Every call it makes uses
impersonation, with `--as=system:serviceaccount:p11-12-pki:pcr-signer`, so the
API server applies the RBAC from step 1 to it and nothing else. The runner's
own credentials are never used to read a request or write a status. The `sk`
function below is that impersonation. A real signer runs as a Pod under that
ServiceAccount.

For each pending request the signer reads the `stubPKCS10Request`, checks that
the key is ECDSAP256, and looks the ServiceAccount up in the policy. It then
either denies the request or issues a leaf of at most one hour from the
workload intermediate, with the SAN
`spiffe://lab.example.com/ns/p11-12-pki/sa/payments`. It writes the status
with `kubectl replace --subresource=status`. A request whose ServiceAccount is
missing from the policy gets a Denied condition with the reason `NotInPolicy`.
The kube-apiserver has already checked the signature on the request, and the
signer relies on that ([signing
requests](https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/)).
The signer needs two small helpers from the script. `ts_after` prints the time
a given number of seconds from now in a given `date` format, and `iso_of`
turns an openssl date into ISO 8601:

```bash
ts_after() { local f="${2#+}"; date -u -d "@$(( $(date +%s) + $1 ))" +"$f" 2>/dev/null || date -u -r "$(( $(date +%s) + $1 ))" +"$f"; }
iso_of() { # an openssl date such as "Dec 10 23:01:41 2026 GMT" to ISO 8601
  date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -j -f "%b %e %T %Y %Z" "$1" +%Y-%m-%dT%H:%M:%SZ
}
```

The signer is this:

```bash
SIGNER_AS="system:serviceaccount:p11-12-pki:pcr-signer"
sk() { kubectl --as="$SIGNER_AS" "$@"; }
pcr_status() { # request-json status-json: write the status through the status subresource
  jq --argjson st "$2" '.status = $st' <<<"$1" | sk replace --subresource=status -f -
}
pcr_sign_pending() {
  local names name json sa max life allowed now_s nb na br chain_json
  names=$(sk get podcertificaterequests -n "$NS_PKI" -o json | jq -r --arg s "$SIGNER" '.items[] | select(.spec.signerName==$s) | select((.status.certificateChain // "")=="") | select(((.status.conditions // []) | length)==0) | .metadata.name')
  allowed=$(sk get configmap pcr-signer-policy -n "$NS_PKI" -o jsonpath='{.data.allowed}')
  for name in $names; do
    json=$(sk get podcertificaterequest "$name" -n "$NS_PKI" -o json)
    sa=$(jq -r '.spec.serviceAccountName' <<<"$json")
    max=$(jq -r '.spec.maxExpirationSeconds' <<<"$json")
    jq -r '.spec.stubPKCS10Request' <<<"$json" | base64 -d | openssl req -inform DER -out "$name.csr"
    now_s=$(ts_after 0 +%Y-%m-%dT%H:%M:%SZ)
    if ! openssl req -in "$name.csr" -noout -text | grep -q 'prime256v1'; then
      pcr_status "$json" "$(jq -nc --arg t "$now_s" '{conditions:[{type:"Denied",status:"True",reason:"UnsupportedKeyType",message:"this signer issues for ECDSAP256 keys only",lastTransitionTime:$t}]}')"
    elif ! grep -qx "$NS_PKI/$sa" <<<"$allowed"; then
      pcr_status "$json" "$(jq -nc --arg t "$now_s" '{conditions:[{type:"Denied",status:"True",reason:"NotInPolicy",message:"the ServiceAccount is not listed in the signer policy",lastTransitionTime:$t}]}')"
    else
      life=$max; [ "$life" -gt 3600 ] && life=3600
      printf 'subjectAltName=URI:spiffe://lab.example.com/ns/%s/sa/%s\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\nbasicConstraints=critical,CA:false\n' "$NS_PKI" "$sa" > "$name.ext"
      openssl ca -batch -config int-ca.cnf -notext -in "$name.csr" -out "$name.crt" -startdate "$(ts_after 0 +%Y%m%d%H%M%SZ)" -enddate "$(ts_after "$life" +%Y%m%d%H%M%SZ)" -extfile "$name.ext" || continue
      cat "$name.crt" int-workload.crt > "$name.chain"
      nb=$(iso_of "$(openssl x509 -in "$name.crt" -noout -startdate | cut -d= -f2)")
      na=$(iso_of "$(openssl x509 -in "$name.crt" -noout -enddate | cut -d= -f2)")
      br=$(ts_after "${PCR_REFRESH_IN:-660}" +%Y-%m-%dT%H:%M:%SZ)
      chain_json=$(jq -nc --rawfile chain "$name.chain" --arg nb "$nb" --arg na "$na" --arg br "$br" --arg t "$now_s" '{certificateChain:$chain,notBefore:$nb,notAfter:$na,beginRefreshAt:$br,conditions:[{type:"Issued",status:"True",reason:"Issued",message:"issued by the p11-12 signer",lastTransitionTime:$t}]}')
      pcr_status "$json" "$chain_json"
    fi
  done
}
```

```bash
kubectl get podcertificaterequests -n "$NS_PKI" -o json | jq -r '.items[] | [.spec.podName, .spec.serviceAccountName, ((.status.conditions // []) | map(.type + "/" + .reason) | join(","))] | @tsv'
```

<!-- gate: output -->
```text
payments    payments    Issued/Issued
intruder    intruder    Denied/NotInPolicy
```

The `payments` Pod starts. The `intruder` Pod stays in `ContainerCreating`.
The Kubernetes documentation does not say what a denial does to a Pod, and the
lab recorded only that this Pod did not reach `Running`, which is the expected
result here.

```bash
kubectl get pods payments intruder -n "$NS_PKI" --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
payments 1/1 Running
intruder 0/1 ContainerCreating
```

Read the chain the signer issued to `payments`. It holds two certificates: the
leaf and the intermediate. The SAN and the EKU are the ones the workload needs
for both server and client TLS.

```bash
grep -c 'BEGIN CERTIFICATE' payments-chain.pem
```

<!-- gate: output -->
```text
2
```

```bash
openssl x509 -in payments-chain.pem -noout -issuer -dates -ext subjectAltName,extendedKeyUsage
```

<!-- gate: output -->
```text
issuer=O=p11-12 lab, CN=p11-12 workload intermediate
notBefore=Dec 10 23:54:11 2026 GMT
notAfter=Dec 11 00:54:11 2026 GMT
X509v3 Subject Alternative Name: 
    URI:spiffe://lab.example.com/ns/p11-12-pki/sa/payments
X509v3 Extended Key Usage: 
    TLS Web Server Authentication, TLS Web Client Authentication
```

The leaf lasts one hour, which is inside the one-hour cap the signer applies.
Verify the chain against the root from the ClusterTrustBundle. The
`payments-ca.pem` file is that root.

```bash
openssl verify -CAfile payments-ca.pem -untrusted payments-chain.pem payments-chain.pem
```

<!-- gate: output -->
```text
payments-chain.pem: OK
```

**Step 4: the kubelet files a second request when beginRefreshAt passes, and
the file in the Pod changes**

The signer sets `beginRefreshAt` in the status, 11 minutes after issue
(`PCR_REFRESH_IN` defaults to 660 seconds). The API reference describes it as
a suggested time to begin refreshing. When it passes, the kubelet files a
second request, and the signer answers it. The kube-apiserver rejects a status
whose `beginRefreshAt` is less than 10 minutes after `notBefore`, which is why
the signer asks for 11. It also requires `beginRefreshAt` to be at least 10
minutes before `notAfter`, so a one-hour certificate leaves a refresh window of
10 to 50 minutes (kubernetes v1.37.0,
`pkg/apis/certificates/validation/validation.go`). The script waits for the new certificate for up to
about 17 minutes. The list below shows both requests.

```bash
kubectl get podcertificaterequests -n "$NS_PKI" -o json | jq -r '.items[] | select(.spec.podName=="payments") | [.metadata.name, .status.conditions[0].type, .status.notBefore, .status.beginRefreshAt] | @tsv' | sed -E 's/payments-[a-z0-9]+/payments-<id>/'
```

<!-- gate: output -->
```text
req-7mqxt   Issued  2026-12-10T23:54:11Z    2026-12-11T00:05:11Z
req-8h7s5   Issued  2026-12-11T00:10:06Z    2026-12-11T00:21:06Z
```

The `sed` in that command matches nothing, because the request names are
`req-` followed by five characters, so the names are shown as they are. The
first `beginRefreshAt` sits 11 minutes after the first `notBefore`. The
second request appeared about 5 minutes after that `beginRefreshAt`, so
`beginRefreshAt` is a hint about the kubelet's schedule, not a contract. The
second certificate arrived about 16 minutes after the first. The script's wait
allows about 17, so a slower kubelet could make this one check fail.

The script reads the certificate file in the running Pod with `kubectl exec`
until its serial differs from the first one, then prints the result:

<!-- gate: output -->
```text
serial changed inside the running Pod: yes
```

The refresh is the point of the design. A short leaf that the kubelet renews
on schedule is a rotation that needs no human, and the lab did nothing to the
Pod between the two serials.

Every field of the request, including `maxExpirationSeconds` and
`stubPKCS10Request`, is listed in the API reference linked above.

### Part 6: SPIRE from the project's hardened chart

SPIRE comes from the SPIFFE project's hardened chart repository. The lab pins
two charts, spire-crds 0.6.1 and spire 0.31.1, and checks each archive against
the SHA-256 in the repository index at
https://spiffe.github.io/helm-charts-hardened/index.yaml before it installs
anything. The second half of the sequence diagram under "Diagrams" is what
this part runs.

**Step 1: the charts, checked against the digests in the repository index.**

```bash
pull_repo spire-crds "$SPIRE_CRDS_VERSION" "$SPIRE_CRDS_SHA256"
```

<!-- gate: output -->
```text
spire-crds-0.6.1.tgz: OK
```

```bash
pull_repo spire "$SPIRE_CHART_VERSION" "$SPIRE_CHART_SHA256"
```

<!-- gate: output -->
```text
spire-0.31.1.tgz: OK
```

`OK` means the archive's digest matches the index. The lab re-checks both
archives on every run.

**Step 2: install the CRDs, then SPIRE.** The values file sets the trust
domain and the cluster name that the node attestor uses, turns on the chart's
recommended production settings, and pins every image by digest. It keeps the
server's data on an `emptyDir`, which the chart marks as for testing only. It
switches off the chart's default ClusterSPIFFEID and the OIDC discovery
provider workload. The chart still creates two other ClusterSPIFFEID objects,
`oidc-discovery-provider` and `test-keys`, that select no Pod this lab runs,
which is why Part 8 counts three:

```yaml
global:
  spire:
    clusterName: lab
    trustDomain: lab.example.org
    caSubject:
      country: XX
      organization: p11-12 lab
      commonName: lab.example.org
    recommendations:
      enabled: true
    namespaces:
      server:
        name: p11-12-spire-server
      system:
        name: p11-12-spire-system
    tools:
      kubectl:
        tag: "v1.35.0@sha256:0bb95b2a450875fc8ceaea2f9987a99fe27c228846e2e00b93b65ebb0d59034e"
spire-server:
  image:
    tag: "1.16.0@sha256:ff546f4c62dafc479a0cd79eae9a7b6df2975754d75efd31706098e0d7548837"
  persistence:
    type: emptyDir
  controllerManager:
    image:
      tag: "0.8.1@sha256:4d2e7d0f46535190a0fb6b276db44b8b3fd9376b9f42e58c643ba407a3e5e15e"
    identities:
      clusterSPIFFEIDs:
        default:
          enabled: false
spire-agent:
  image:
    tag: "1.16.0@sha256:ab3a8ce70435374cc5d84c81eabf0278dc046ddbc0a736d59694ba9e5975b1b6"
spiffe-csi-driver:
  image:
    tag: "0.4.0@sha256:c8852e1fd48421aae805847abb083abf50e709bce373476ef1bb86e6039f73a4"
  nodeDriverRegistrar:
    image:
      tag: "v2.18.0@sha256:b7fefd08651f00ac4df1a196ed4c621c2451fbb899297fe9fad9e36c667af0c0"
spiffe-oidc-discovery-provider:
  enabled: false
```

The CRDs go in first, then the chart:

```bash
helm install spire-crds "charts/spire-crds-$SPIRE_CRDS_VERSION.tgz" -n "$NS_SPS" 2>&1 | grep -E '^(NAME|STATUS|REVISION):'
```

<!-- gate: output -->
```text
NAME: spire-crds
STATUS: deployed
REVISION: 1
```

```bash
helm install spire "charts/spire-$SPIRE_CHART_VERSION.tgz" -n "$NS_SPS" -f spire-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION):|would violate' | sed -E 's/^I[0-9]+ [0-9:.]+ +[0-9]+ warnings.go:[0-9]+\] "Warning: /Warning: /; s/\\"/"/g' | cut -c1-230
```

<!-- gate: output -->
```text
Warning: would violate PodSecurity "restricted:v1.37": privileged (container "spiffe-csi-driver" must not set securityContext.privileged=true), allowPrivilegeEscalation != false (container "spiffe-csi-driver" must set securityCont
Warning: would violate PodSecurity "restricted:v1.37": host namespaces (hostNetwork=true, hostPID=true), allowPrivilegeEscalation != false (containers "ensure-alternate-names", "fsgroupfix", "spire-agent" must set securityContext.
NAME: spire
STATUS: deployed
REVISION: 1
```

The two warnings name the fields that the `restricted` level rejects. The
agent sets `hostNetwork`, `hostPID` and `allowPrivilegeEscalation`. The CSI
driver sets `privileged`, and it also sets `allowPrivilegeEscalation`. The lab
cuts each warning at 230 columns, which is why the lines stop mid-sentence.

Those two components cannot meet `restricted`, so the lab gives them their own
namespace, `p11-12-spire-system`, labelled `privileged`. The server stays in
`p11-12-spire-server`, labelled `restricted`. The privilege is confined to the
namespace that needs it, and the server's namespace keeps the restricted
check.

```bash
kubectl get pods -n "$NS_SPS" --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
spire-server-0 2/2 Running
```

```bash
kubectl get pods -n "$NS_SPY" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{5}$/-<id>/'
```

<!-- gate: output -->
```text
spire-agent-x6dtw 0/1 Running
spire-spiffe-csi-driver-z95lw 2/2 Running
```

```bash
kubectl get ns "$NS_SPS" "$NS_SPY" -L pod-security.kubernetes.io/enforce --no-headers | awk '{print $1, $NF}'
```

<!-- gate: output -->
```text
p11-12-spire-server restricted
p11-12-spire-system privileged
```

The server pod is 2/2 Running. In the second listing the agent pod is still
0/1 Running. Step 3 asks the server which agents it has attested.

**Step 3: the server attested the node.** This is the server's own view of the
node. The server attests each agent through the `k8s_psat` node attestor,
which checks the agent's projected ServiceAccount token with the Kubernetes
TokenReview API. The upstream plugin page describes the details:
https://github.com/spiffe/spire/blob/v1.16.0/doc/plugin_server_nodeattestor_k8s_psat.md

```bash
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server agent list -socketPath /tmp/spire-server/private/api.sock | sed -E 's#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/^Serial number.*//; /^$/d'
```

<!-- gate: output -->
```text
Found 1 attested agent:
SPIFFE ID         : spiffe://lab.example.org/spire/agent/k8s_psat/lab/<node-uid>
Attestation type  : k8s_psat
Expiration time   : 2026-12-11 04:10:46 +0000 UTC
Can re-attest     : true
Agent version     : 1.16.0
```

The agent has a SPIFFE ID of its own, under `spire/agent`. The workload entry
in step 4 names that ID as its parent. The listing shows the expiration time
in UTC and `Can re-attest: true`.

**Step 4: a ClusterSPIFFEID selects the workload, and the controller manager
writes the registration entry.** A ClusterSPIFFEID tells the controller
manager which Pods get a SPIFFE ID, and the controller manager writes the
registration entry on the server. The `className` matters: a ClusterSPIFFEID
without it is ignored by this chart's controller manager, which is the second
thing that went wrong in the first runs. The template builds the ID from the
Pod's namespace and ServiceAccount, the `podSelector` picks Pods by a label,
and `ttl` and `jwtTtl` set the two lifetimes.

```text
# spire-id.yaml: apiVersion spire.spiffe.io/v1alpha1, kind ClusterSPIFFEID.
# A fragment: the metadata and spec of the object, without its two type lines.
metadata:
  name: p11-12-payments
spec:
  className: p11-12-spire-server-spire
  spiffeIDTemplate: "spiffe://{{ .TrustDomain }}/ns/{{ .PodMeta.Namespace }}/sa/{{ .PodSpec.ServiceAccountName }}"
  podSelector:
    matchLabels:
      p11-12/identity: payments
  namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: p11-12-pki
  ttl: 10m
  jwtTtl: 5m
```

A Pod in `p11-12-pki` with the label `p11-12/identity: payments` that runs as
ServiceAccount `spire-payments` gets the ID
`spiffe://lab.example.org/ns/p11-12-pki/sa/spire-payments` from this template.
The lab applies the ClusterSPIFFEID and a workload that matches it, and
prints:

<!-- gate: output -->
```text
clusterspiffeid.spire.spiffe.io/p11-12-payments created
```

<!-- gate: output -->
```text
serviceaccount/spire-payments created
pod/spire-payments created
```

The workload carries the baseline from [Part 05
ch.02](../05-security/02-pod-security.md). The SPIFFE socket is not in the
image. It comes through the SPIFFE CSI driver that step 2 installed. The
spire-agent image has no shell, so the Pod runs a second container, `sh`, from
busybox, and the two containers share an `emptyDir`. The `cli` container runs
the agent commands, and the shared volume holds the files the commands write.
The Pod is applied from `spire-workload.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: spire-payments
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: spire-payments
  namespace: p11-12-pki
  labels:
    p11-12/identity: payments
spec:
  serviceAccountName: spire-payments
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    fsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: cli
      image: ghcr.io/spiffe/spire-agent@sha256:ab3a8ce70435374cc5d84c81eabf0278dc046ddbc0a736d59694ba9e5975b1b6  # spire-agent 1.16.0, used here as a Workload API client
      command: ["/opt/spire/bin/spire-agent", "api", "watch", "-socketPath", "/spiffe-workload-api/spire-agent.sock"]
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
          memory: 64Mi
      volumeMounts:
        - name: spiffe-workload-api
          mountPath: /spiffe-workload-api
          readOnly: true
        - name: svid
          mountPath: /svid
        - name: tmp
          mountPath: /tmp
    - name: sh
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, as in lab 05.01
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
        - name: svid
          mountPath: /svid
          readOnly: true
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: spiffe-workload-api
      csi:
        driver: csi.spiffe.io
        readOnly: true
    - name: svid
      emptyDir: {}
    - name: tmp
      emptyDir: {}
```

The entry is what the server now holds:

```bash
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock -spiffeID "spiffe://$TD/ns/$NS_PKI/sa/spire-payments" | sed -E 's/^(Entry ID +:).*/\1 <id>/; s#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/(k8s:pod-uid:).*/\1<uid>/; s/(k8s:pod-name:).*/\1<pod>/; s/(k8s:node-name:).*/\1<node>/; /^Revision|^Hint|^Admin|^Downstream|^Expiration/d'
```

<!-- gate: output -->
```text
Found 1 entry
Entry ID                : <id>
SPIFFE ID               : spiffe://lab.example.org/ns/p11-12-pki/sa/spire-payments
Parent ID               : spiffe://lab.example.org/spire/agent/k8s_psat/lab/<node-uid>
X509-SVID TTL           : 600
JWT-SVID TTL            : 300
Selector                : k8s:pod-uid:<uid>
```

The parent is the agent from step 3. The X509-SVID TTL is 600 and the JWT-SVID
TTL is 300, both in seconds. The selector is `k8s:pod-uid`.

The Kubernetes workload attestor finds the calling Pod by cgroup membership,
then asks the kubelet about it. The upstream plugin page says cgroup
membership is authoritative only against unprivileged workloads:
https://github.com/spiffe/spire/blob/v1.16.0/doc/plugin_agent_workloadattestor_k8s.md
The entry the controller manager wrote selects on the Pod UID, which names one
Pod instance and not every Pod that runs as the ServiceAccount.

**Step 5: the workload fetches its X509-SVID from the Workload API.** The lab
then reads it. The `-write` flag is what puts the PEM files on the shared
volume. The agent can need a few seconds after the entry exists before it
answers, so the script polls until the Workload API answers:

```bash
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api fetch x509 -socketPath /spiffe-workload-api/spire-agent.sock -write /svid | sed -E 's/^(Received) [0-9]+ .*/\1 <n> svid after <t>/'
```

<!-- gate: output -->
```text
Received <n> svid after <t>
```

<!-- gate: output -->
```text
SPIFFE ID:      spiffe://lab.example.org/ns/p11-12-pki/sa/spire-payments
SVID Valid After:   2026-12-11 00:10:41 +0000 UTC
SVID Valid Until:   2026-12-11 00:20:51 +0000 UTC
CA #1 Valid After:  2026-12-11 00:10:13 +0000 UTC
CA #1 Valid Until:  2026-12-12 00:10:23 +0000 UTC

Writing SVID #0 to file /svid/svid.0.pem.
Writing key #0 to file /svid/svid.0.key.
Writing bundle #0 to file /svid/bundle.0.pem.
```

The lab's sed replaces the count and timing with placeholders in the first
line. The rest is the agent's own output. The SVID is valid for 610 seconds,
from 00:10:41 to 00:20:51. The entry's X509-SVID TTL is 600, and the output
does not explain the 10-second difference. The CA listed above it is valid for
one day.

The lab reads the leaf with openssl:

```bash
openssl x509 -in spire-svid.pem -noout -issuer -dates -ext subjectAltName,keyUsage,extendedKeyUsage
```

<!-- gate: output -->
```text
issuer=C=XX, O=p11-12 lab, CN=lab.example.org, serialNumber=337162611596122002673693994134540710579
notBefore=Dec 11 00:10:41 2026 GMT
notAfter=Dec 11 00:20:51 2026 GMT
X509v3 Key Usage: critical
    Digital Signature, Key Encipherment, Key Agreement
X509v3 Extended Key Usage: 
    TLS Web Server Authentication, TLS Web Client Authentication
X509v3 Subject Alternative Name: 
    URI:spiffe://lab.example.org/ns/p11-12-pki/sa/spire-payments
```

The SAN holds exactly one URI, the SPIFFE ID. The leaf carries both server and
client EKUs. The X509-SVID standard requires exactly one URI SAN, `cA` false,
`digitalSignature` set, and neither `keyCertSign` nor `cRLSign` set. The full
set of rules is at
https://github.com/spiffe/spiffe/blob/main/standards/X509-SVID.md

```bash
openssl verify -CAfile spire-bundle.pem spire-svid.pem
```

<!-- gate: output -->
```text
spire-svid.pem: OK
```

**Step 6: the same workload asks for a JWT-SVID.** The lab decodes the header
and the claims, and it never prints the token itself:

```bash
b64url_decode "$(echo "$JWT" | cut -d. -f1)" | jq -c '{alg, typ}'
```

<!-- gate: output -->
```text
{"alg":"RS256","typ":"JWT"}
```

```bash
b64url_decode "$(echo "$JWT" | cut -d. -f2)" | jq -c '{sub, aud, lifetime_seconds: (.exp - .iat)}'
```

<!-- gate: output -->
```text
{"sub":"spiffe://lab.example.org/ns/p11-12-pki/sa/spire-payments","aud":["p11-12-demo"],"lifetime_seconds":300}
```

The header says RS256, and the subject is the SPIFFE ID. The audience is
`p11-12-demo`, and the token lives 300 seconds. The JWT-SVID standard makes
`sub` the SPIFFE ID and makes `aud` and `exp` mandatory. Validators reject a
token with no audience.

```bash
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api validate jwt -audience p11-12-demo -svid "$JWT" -socketPath /spiffe-workload-api/spire-agent.sock | head -1
```

<!-- gate: output -->
```text
SVID is valid.
```

A JWT-SVID is a bearer token. Anyone who holds it can present it, and the
standard says such tokens are open to replay. The audience check is the
control that matters here: a service that expects another audience refuses the
token. The standard is at
https://github.com/spiffe/spiffe/blob/main/standards/JWT-SVID.md

**Step 6b. This is a deliberate action.** The same token goes to a service
that expects the audience `p11-12-other`:

```bash
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api validate jwt -audience p11-12-other -svid "$JWT" -socketPath /spiffe-workload-api/spire-agent.sock 2>&1 | sed -E 's/(token|svid)[^ ]*eyJ[^ ]*/\1 <redacted>/' | head -2
```

<!-- gate: output -->
```text
SVID is not valid: expected audience in ["p11-12-other"] (audience=["p11-12-demo"])
command terminated with exit code 1
```

The refusal is the result the chapter wants. The token is valid for the
service it was issued for, and the other service turns it down. A stolen token
is still usable against the audience it names, so keep audiences narrow and
TTLs short.

The registration model, with the parent, the selectors and the entry, is
described at https://spiffe.io/docs/latest/deploying/registering/. The agent
commands used above (`api fetch x509`, `api fetch jwt`, `api validate jwt`)
are listed at https://github.com/spiffe/spire/blob/v1.16.0/doc/spire_agent.md

### Part 7: a cert-manager issued SVID in an Istio ambient mesh

Part 6 issued identities from SPIRE. This part issues the mesh's workload
identities from cert-manager instead. The mesh intermediate is a cert-manager
Issuer, and istio-csr sends the mesh's certificate requests through it. Istio
1.32.1 runs in ambient mode, with its image digests pinned. Istio 1.32
supports Kubernetes 1.33 to 1.37:
https://istio.io/latest/docs/releases/supported-releases/

**Step 1: the mesh intermediate becomes an Issuer, and istio-csr gets the
root.** The mesh intermediate is an Issuer in `istio-system`. The
intermediate's key and certificate go into a TLS Secret there. The root
certificate goes into a Secret in the cert-manager namespace, and istio-csr is
pinned to that root instead of discovering it. Discovery could enable a signer
hijack if a signer token is stolen, so the lab pins the root.

```bash
kubectl create secret tls istio-ca -n "$NS_ISTIO" --cert=int-mesh.crt --key=int-mesh.key
```

```bash
kubectl create secret generic istio-root-ca -n "$NS_CM" --from-file=ca.pem=root.crt
```

The Issuer is applied from the lab's `istio-issuer.yaml`:

```yaml
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: istio-ca
  namespace: istio-system
spec:
  ca:
    secretName: istio-ca
```

<!-- gate: output -->
```text
issuer.cert-manager.io/istio-ca created
```

istio-csr comes from the pinned OCI chart. The lab pulls it and checks the
digest before the install:

```bash
pull_oci oci://quay.io/jetstack/charts/cert-manager-istio-csr "$CSR_CHART_VERSION" "$CSR_CHART_DIGEST"
```

<!-- gate: output -->
```text
Pulled: quay.io/jetstack/charts/cert-manager-istio-csr:v0.20.0
Digest: sha256:d9017fc3ae72f6a036bd42cc55593394a1d7a8f1cee3426b481a97f24ae588a6
digest matches the pinned value
```

The values file pins the istio-csr image by digest and gives istio-csr the
root from the Secret as a file, so it does not discover one. It sets the trust
domain `cluster.local`, points istio-csr at the `istio-ca` Issuer, keeps the
CertificateRequests (`preserveCertificateRequests`, which step 4 needs), and
trusts ztunnel's ServiceAccount as a node account:

```yaml
image:
  digest: sha256:633ed3cb53cb5ee9b82e0e19285921ee2c00fed9a8645a2605faf5aa25b844b3  # cert-manager-istio-csr v0.20.0
app:
  tls:
    trustDomain: cluster.local
    rootCAFile: /var/run/secrets/istio-csr/ca.pem
    certificateDNSNames:
      - cert-manager-istio-csr.p11-12-cert-manager.svc
  certmanager:
    namespace: istio-system
    preserveCertificateRequests: true
    issuer:
      name: istio-ca
      kind: Issuer
      group: cert-manager.io
  server:
    caTrustedNodeAccounts: istio-system/ztunnel
volumes:
  - name: root-ca
    secret:
      secretName: istio-root-ca
volumeMounts:
  - name: root-ca
    mountPath: /var/run/secrets/istio-csr
```

```bash
helm install cert-manager-istio-csr "charts/cert-manager-istio-csr-$CSR_CHART_VERSION.tgz" -n "$NS_CM" -f istio-csr-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS|REVISION):'
```

<!-- gate: output -->
```text
NAME: cert-manager-istio-csr
STATUS: deployed
REVISION: 1
```

The istio-csr install page is the reference for the pinned root and the Issuer
requirements: https://cert-manager.io/docs/usage/istio-csr/installation/

istiod's own serving certificate is a cert-manager Certificate too. The lab
checks that it is Ready:

```bash
kubectl get certificate -n "$NS_ISTIO" --no-headers | awk '{print $1, $2}'
```

<!-- gate: output -->
```text
istiod True
```

**Step 2: install Istio ambient with `istioctl`.** istiod stops being a CA
(`ENABLE_CA_SERVER` is `false`), and both istiod and ztunnel now ask istio-csr
for certificates through `caAddress`. The `istio-op.yaml` file pins the images
by digest:

```yaml
apiVersion: install.istio.io/v1
kind: IstioOperator
metadata:
  namespace: istio-system
spec:
  profile: ambient
  meshConfig:
    trustDomain: cluster.local
  values:
    global:
      variant: ""
      caAddress: cert-manager-istio-csr.p11-12-cert-manager.svc:443
    pilot:
      tag: "1.32.1-distroless@sha256:15caa91e49ec980a1af89548969ca910463b4741a8877577eb4505e431dd03a5"
    cni:
      tag: "1.32.1-distroless@sha256:ffe623c9d4742a4694fa248b03341f533ad9e038debe78e289213d1bcbe9cd3a"
    ztunnel:
      tag: "1.32.1-distroless@sha256:9a372db65e04b6c864673db960f43855c18556aa662f88011dd04a99af63749e"
  components:
    pilot:
      k8s:
        env:
          - name: ENABLE_CA_SERVER
            value: "false"
```

The install and the Pods it leaves:

```bash
istioctl install -y -f istio-op.yaml --readiness-timeout 6m 2>&1 | sed 's/[^[:print:]]//g' | sed -E 's/^ *//' | grep -E 'installed|Installation complete|Error|error' | head -12
```

<!-- gate: output -->
```text
✔ Istio core installed ⛵️
✔ Istiod installed 🧠
✔ CNI installed 🪢
✔ Ztunnel installed 🔒
✔ Installation completeThe ambient profile has been installed successfully, enjoy Istio without sidecars!
```

```bash
kubectl get pods -n "$NS_ISTIO" --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[a-z0-9]{8,10}-[a-z0-9]{5}$/-<id>/; s/-[a-z0-9]{5}$/-<id>/'
```

<!-- gate: output -->
```text
istio-cni-node-xtm8r 1/1 Running
istiod-6f8b59658d-xsk49 1/1 Running
ztunnel-94qw2 1/1 Running
```

The ambient install puts no sidecar in the workload Pods. Each node runs a
ztunnel, and ztunnel carries the traffic over mTLS. The data-plane page
explains the rest: ztunnel holds one certificate per workload identity on its
node, it authenticates to the CA with its own identity while asking for
another workload's identity, and the CA checks that permission with a
Kubernetes ServiceAccount token:
https://istio.io/latest/docs/ambient/architecture/data-plane/

**Step 3: two Pods in the enrolled namespace, strict mTLS, and an outsider.**
The `echo` and `client` Pods run in `p11-12-mesh`, which carries the ambient
label. A Service fronts `echo`, and a `PeerAuthentication` set to `STRICT`
makes the namespace accept only mTLS. The `outsider` Pod runs in `p11-12-pki`,
which is not enrolled. Each Pod has a ServiceAccount of its own name and
carries the baseline. `mesh-workloads.yaml` holds all of it:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: echo
  namespace: p11-12-mesh
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: echo
  namespace: p11-12-mesh
  labels:
    app.kubernetes.io/name: echo
spec:
  serviceAccountName: echo
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, same digest as 05.01
      command: ["sh", "-c", "mkdir -p /tmp/www && echo ok > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]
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
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: client
  namespace: p11-12-mesh
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p11-12-mesh
  labels:
    app.kubernetes.io/name: client
spec:
  serviceAccountName: client
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, same digest as 05.01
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
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: outsider
  namespace: p11-12-pki
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: outsider
  namespace: p11-12-pki
  labels:
    app.kubernetes.io/name: outsider
spec:
  serviceAccountName: outsider
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662  # busybox, same digest as 05.01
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
  volumes:
    - name: tmp
      emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: echo
  namespace: p11-12-mesh
spec:
  selector:
    app.kubernetes.io/name: echo
  ports:
    - name: http
      port: 8080
      targetPort: 8080
```

The same file ends with the PeerAuthentication. It is shown apart because it
is a different kind of object:

```yaml
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata:
  name: strict
  namespace: p11-12-mesh
spec:
  mtls:
    mode: STRICT
```

The apply prints:

<!-- gate: output -->
```text
serviceaccount/echo created
pod/echo created
serviceaccount/client created
pod/client created
serviceaccount/outsider created
pod/outsider created
service/echo created
peerauthentication.security.istio.io/strict created
```

The client is inside the mesh, so its request goes through ztunnel and
succeeds:

```bash
kubectl exec -n "$NS_MESH" client -- wget -q -O- -T 10 http://echo.p11-12-mesh.svc:8080/
```

<!-- gate: output -->
```text
ok
```

**Step 3b. This is a deliberate action.** The outsider Pod sits in
`p11-12-pki`, outside the mesh, and sends plaintext to the same Service:

```bash
kubectl exec -n "$NS_PKI" outsider -- wget -q -O- -T 8 http://echo.p11-12-mesh.svc:8080/ 2>&1 | head -2; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```text
wget: error getting response: Connection reset by peer
command terminated with exit code 1
exit=1
```

`STRICT` means the namespace accepts only mTLS. The outsider is not enrolled
in the mesh and sends plaintext, and the connection is reset. This failure is
the control working.

**Step 4: the SVIDs the node proxy holds.** `istioctl ztunnel-config
certificates` asks the ztunnel Pod for the SVIDs it holds, and the lab filters
the output to the `client` identity:

```bash
istioctl ztunnel-config certificates "$ZT.istio-system" 2>&1 | grep -E 'CERTIFICATE|sa/client'
```

<!-- gate: output -->
```text
CERTIFICATE NAME                                    TYPE             STATUS        VALID CERT     SERIAL NUMBER                                NOT AFTER                NOT BEFORE
spiffe://cluster.local/ns/p11-12-mesh/sa/client     Leaf             Available     true           55247110c3c3814ee30701efa746e73707dcf078     2026-12-11T01:11:27Z     2026-12-11T00:11:27Z
spiffe://cluster.local/ns/p11-12-mesh/sa/client     Intermediate     Available     true           4eabafc14f5e76cd2ece90328fa299d2a993b16f     2027-12-10T23:52:59Z     2026-12-10T23:52:59Z
spiffe://cluster.local/ns/p11-12-mesh/sa/client     Root             Available     true           50419363e7fb726649e2e739f1fe70343215a3ec     2036-12-07T23:52:59Z     2026-12-10T23:52:59Z
```

ztunnel holds three certificates for the identity: the leaf, the intermediate
and the root. The leaf lives one hour. The intermediate and the root have
their own lifetimes, shown in the NOT AFTER column.

The lab then reads ztunnel's config dump, through a port-forward to its admin
port 15000, for the leaf's chain and lifetime:

```bash
jq -c '.certificates[] | select(.identity | test("sa/client$")) | {identity, state, chain_length: (.certChain | length), leaf_valid_seconds: ((.certChain[0].expirationTime | fromdate) - (.certChain[0].validFrom | fromdate))}' ztunnel-dump.json
```

<!-- gate: output -->
```text
{"identity":"spiffe://cluster.local/ns/p11-12-mesh/sa/client","state":"Available","chain_length":2,"leaf_valid_seconds":3600}
```

The leaf is valid for 3600 seconds, and the dump's chain for the identity
holds two certificates. `istioctl` listed a third row labelled Root. The
transcript does not show where ztunnel keeps that root.

The lab then matches ztunnel's serial to the certificate that cert-manager
issued for the CertificateRequest:

```bash
echo "ztunnel serial: $ZSERIAL_HEX"; openssl x509 -in mesh-svid.pem -noout -serial | sed 's/^serial=/cert-manager serial: /'
```

<!-- gate: output -->
```text
ztunnel serial: 55247110C3C3814EE30701EFA746E73707DCF078
cert-manager serial: 55247110C3C3814EE30701EFA746E73707DCF078
```

The two serials are equal. The issuer and the lifetime come from the same
certificate:

```bash
openssl x509 -in mesh-svid.pem -noout -issuer -dates -ext subjectAltName,extendedKeyUsage
```

<!-- gate: output -->
```text
issuer=O=p11-12 lab, CN=p11-12 mesh intermediate
notBefore=Dec 11 00:11:27 2026 GMT
notAfter=Dec 11 01:11:27 2026 GMT
X509v3 Extended Key Usage: 
    TLS Web Client Authentication, TLS Web Server Authentication
X509v3 Subject Alternative Name: critical
    URI:spiffe://cluster.local/ns/p11-12-mesh/sa/client
```

The issuer is the p11-12 mesh intermediate, and the SAN is the mesh identity
`spiffe://cluster.local/ns/p11-12-mesh/sa/client`. The lifetime is one hour,
matching the leaf that ztunnel reports.

```bash
openssl verify -CAfile root.crt -untrusted mesh-svid.pem mesh-svid.pem
```

<!-- gate: output -->
```text
mesh-svid.pem: OK
```

[11.04](04-service-mesh.md) says that reading a ztunnel's certificates is cited
there and not captured. This step captures it. The honest limit is that
ztunnel does not expose the certificate as PEM. The config dump has no field
for it, so the chapter cannot show the bytes ztunnel holds. It ties the two
together by serial number. Equal serials show that ztunnel holds the
certificate cert-manager issued, and no more than that.

**Step 5: the identities ztunnel logged for the successful request.** Both
sides of the connection appear in the log:

```bash
kubectl logs -n "$NS_ISTIO" "$ZT" --tail=-1 | grep -E 'src.identity|dst.identity' | grep -oE 'src\.identity="[^"]+"|dst\.identity="[^"]+"' | grep 'p11-12-mesh' | sort -u
```

<!-- gate: output -->
```text
dst.identity="spiffe://cluster.local/ns/p11-12-mesh/sa/echo"
src.identity="spiffe://cluster.local/ns/p11-12-mesh/sa/client"
```

The source is `sa/client` and the destination is `sa/echo`. The log names the
identity on each side of the connection.

### Part 8: an inventory of the non-human identities

Every ServiceAccount in this lab is a non-human identity. Each one can hold a
token, a role binding, or both. This part covers ServiceAccounts, their tokens
and the objects that issue identity. It does not cover cloud roles or CI
identities (see Cited, not run). The OWASP Non-Human Identities Top 10 names
the risks this part checks: NHI1 Improper Offboarding, NHI5 Overprivileged NHI
and NHI7 Long-Lived Secrets. The list is at
https://owasp.github.io/www-project-non-human-identities-top-10/2025/top-10-2025

**Step 1: ServiceAccounts per namespace, and the legacy token Secrets.** The
lab counts the ServiceAccounts in its namespaces and checks for the legacy
token Secrets that older clusters created for each ServiceAccount:

```bash
kubectl get serviceaccounts -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | .metadata.namespace' | sort | uniq -c
```

<!-- gate: output -->
```text
      5 istio-system
      6 p11-12-cert-manager
      3 p11-12-mesh
      7 p11-12-pki
      2 p11-12-spire-server
      3 p11-12-spire-system
```

```bash
kubectl get secrets -A -o json | jq '[.items[] | select(.type == "kubernetes.io/service-account-token")] | length'
```

<!-- gate: output -->
```text
0
```

The count is zero. A legacy token Secret is a long-lived credential stored as
a Secret, which is the NHI7 pattern, so zero is the result to keep. Step 3
shows the tokens the lab's Pods do use.

**Step 2: ServiceAccounts bound cluster-wide to a role that reads Secrets or
uses a wildcard verb.** The lab saves the ClusterRoleBindings as `crb.json`
and the ClusterRoles as `cr.json`, and runs this `inventory.jq` filter over
them. It flags a role that can get, list or watch Secrets, that has a wildcard
verb, or that has `escalate`, `bind` or `impersonate`:

```jq
($cr[0].items | map({(.metadata.name): .rules}) | add) as $roles
| [ .items[] | . as $b | ($b.subjects // [])[] | select(.kind == "ServiceAccount")
    | select(.namespace | test("^p11-12-|^istio-system$"))
    | { sa: (.namespace + "/" + .name), role: $b.roleRef.name,
        flags: ( ($roles[$b.roleRef.name] // [])
          | map( ( if ((.resources // []) | index("secrets")) and ((.verbs // []) | map(select(. == "get" or . == "list" or . == "watch" or . == "*")) | length > 0) then "reads-secrets" else empty end ),
                 ( if ((.verbs // []) | index("*")) then "wildcard-verb" else empty end ),
                 ( if ((.verbs // []) | map(select(. == "escalate" or . == "bind" or . == "impersonate")) | length > 0) then "privilege-verb" else empty end ) )
          | unique | join(",") ) } ]
| map(select(.flags != "")) | sort_by(.sa) | .[] | [.sa, .role, .flags] | @tsv
```

The filter runs like this:

```bash
jq -r --slurpfile cr cr.json -f inventory.jq crb.json | sort -u
```

<!-- gate: output -->
```text
istio-system/istio-reader-service-account   istio-reader-clusterrole-istio-system   reads-secrets
istio-system/istiod istiod-clusterrole-istio-system reads-secrets,wildcard-verb
p11-12-cert-manager/cert-manager    cert-manager-controller-certificates    reads-secrets
p11-12-cert-manager/cert-manager    cert-manager-controller-challenges  reads-secrets
p11-12-cert-manager/cert-manager    cert-manager-controller-clusterissuers  reads-secrets
p11-12-cert-manager/cert-manager    cert-manager-controller-issuers reads-secrets
p11-12-cert-manager/cert-manager    cert-manager-controller-orders  reads-secrets
p11-12-cert-manager/cert-manager-cainjector cert-manager-cainjector reads-secrets
```

istiod's role carries two flags, `reads-secrets` and `wildcard-verb`. That is
the category NHI5 names, an identity with more rights than its job needs, and
the inventory makes it visible. Whether the rights are more than istiod needs
is a question for the role's owner, not something the list can answer. The
cert-manager controllers read Secrets as part of issuing certificates. Each of
these is a reason to review the role, not a finding by itself. The lab only
lists them.

**Step 3: projected ServiceAccount tokens, by audience.** The lab lists the
tokens that Pods in its namespaces mount, by namespace, audience and lifetime:

```bash
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | .metadata.namespace as $ns | .spec.volumes[]? | .projected.sources[]? | select(.serviceAccountToken) | [$ns, .serviceAccountToken.audience // "api-server default", (.serviceAccountToken.expirationSeconds | tostring)] | @tsv' | sort | uniq -c
```

<!-- gate: output -->
```text
      3 istio-system    api-server default  3607
      2 istio-system    istio-ca    43200
      5 p11-12-cert-manager api-server default  3607
      1 p11-12-spire-server api-server default  3607
      1 p11-12-spire-system api-server default  3607
      1 p11-12-spire-system spire-server    7200
```

The default audience is the API server, with a lifetime of 3607 seconds. The
istio-ca token has audience `istio-ca` and lives 43200 seconds, which is
twelve hours, the longest in this lab. The SPIRE server's token lives 7200
seconds. Each token's audience names the service it is meant for, and each
lifetime limits how long a stolen copy stays useful. The longest is the one to
ask about first under NHI7.

**Step 4: ServiceAccounts no Pod uses, and a count of the issuing objects.**
The lab lists the ServiceAccounts that no Pod runs as:

```bash
kubectl get pods -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | "\(.metadata.namespace)/\(.spec.serviceAccountName)"' | sort -u > used-sa.txt; kubectl get serviceaccounts -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^p11-12-|^istio-system$")) | select(.metadata.name != "default") | "\(.metadata.namespace)/\(.metadata.name)"' | sort -u > all-sa.txt; comm -13 used-sa.txt all-sa.txt
```

<!-- gate: output -->
```text
istio-system/istio-reader-service-account
p11-12-pki/pcr-signer
```

Two ServiceAccounts exist that no Pod uses. A role bound to one still applies,
whether or not any workload runs as it. They are the candidates for NHI1,
improper offboarding, and each needs a different answer. Istio's
`istio-reader-service-account` has no Pod behind it in this install, so the
question is whether anything needs it. `pcr-signer` is the signer's own
identity, and it has no Pod because the lab's signer runs from the runner
shell through impersonation (Part 5), so it is needed. The list cannot tell
these apart. A person has to.

```bash
for k in clusterspiffeid podcertificaterequests; do echo "$k $(kubectl get $k -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"; done
```

<!-- gate: output -->
```text
clusterspiffeid 3
podcertificaterequests 3
```

The lab then counts the two kinds of object that issue identity. There are
three ClusterSPIFFEIDs. One is the lab's own `p11-12-payments`. The other two
came with the SPIRE chart (`oidc-discovery-provider` and `test-keys`), and the
transcript does not name them. They select no Pod this lab runs. There are
three PodCertificateRequests: two for `payments`, the first and its refresh,
and one for `intruder`. Counting these covers the issuing side as well as the
ServiceAccounts.

The script's quiet checks are not in the transcript. See the lab header for
what the chapter claims about them.

## Cited, not run

The lab ran the steps in the hands-on parts. This section lists what the
chapter cites without running it. Each item is marked **Not run** and names
its source, so you can check it yourself.

### Public certificates

- **Not run.** Public Let's Encrypt issuance and its profiles. The lab used
  Pebble. The profiles set how long a certificate lasts. The classic profile
  issues 90 day certificates, tlsserver issues 45 day certificates, and
  shortlived issues 160 hour certificates for DNS and IP names. The tlsclient
  profile was retired on July 8, 2026.
  Source: [Let's Encrypt profiles][lep].

- **Not run.** Let's Encrypt turned off OCSP on August 6, 2025. It publishes
  revocation only through CRLs, and gives privacy as the reason.
  Source: [OCSP end of life][ocsp].

- **Not run.** DNS-01 against a cloud DNS provider, because the labs of this
  guide run on kind and nothing runs on a cloud account. DNS-01 can issue
  wildcard names and HTTP-01 cannot. cert-manager's in-tree DNS-01 providers
  include Route53, Google and CloudFlare. The maintainers do not test or
  endorse community webhooks. The lab used HTTP-01 against Pebble instead.
  Source: [cert-manager DNS-01][dns01] and [Let's Encrypt challenge
  types][chal].

### ACME challenge failures

- **Not run.** A wrong `ingressClassName` on the solver Ingress. The lab has
  no ingress controller.
  Source: [HTTP-01 solver][http01].

- **Not run.** A failing DNS-01 challenge. It was not attempted.
  Source: [cert-manager DNS-01][dns01].

- **Not run.** The automatic retry after the 1 hour backoff. Step 5e used
  `cmctl renew` and did not wait for it.
  Source: [cert-manager FAQ](https://cert-manager.io/docs/faq/).

### Non-human identity outside the cluster

- **Not run.** Cloud roles and CI identities (workload identity federation, CI
  OIDC tokens) were not inventoried, because the lab runs on kind with no
  cloud account. Part 8 covers in-cluster ServiceAccounts, tokens and issuing
  objects only.
  Source: [OWASP Non-Human Identities Top 10 2025][16] and the cloud identity
  chapter [10.03][17].

### Private CAs and key storage

- **Not run.** Vault PKI and cloud-hosted private CAs, with cert-manager's
  Vault issuer. Vault's guidance is that short TTLs mean fewer revocations and
  shorter CRLs. This chapter does not cover a cloud provider's private CA.
  Source: [Vault PKI][vaultpki] and [cert-manager Vault issuer][vaultiss].

- **Not run.** SPIRE federation, and SPIRE with an upstream CA. The lab's
  values configure no upstream CA for SPIRE. Holding a root key in an HSM or a
  KMS was not run either. The SPIRE concepts page does not describe
  federation, so this chapter does not either.
  Source: [SPIRE concepts][spireconcepts].

- **Not run.** A cert-manager or SPIRE implementation of a
  PodCertificateRequest signer. None was found upstream, so the lab wrote its
  own in shell and openssl, and this chapter does not claim one exists.
  Kubernetes ships no Pod Certificate signer in core, so one must be
  installed.
  Source: [Kubernetes v1.37 pod certificates][k137pc].

- **Not run.** Post-quantum certificates, ML-DSA under FIPS 204, were not
  issued. The certificates in this lab are signed with ECDSA.
  Sources: [NIST FIPS approval][fipsnews] and [NIST IR 8547][ir8547].

### Post-quantum

These points are factual and cited. The lab did not test any of them.

- **Not run.** NIST approved FIPS 203, 204 and 205 on August 13, 2024.
  Source: [NIST post-quantum approval][fipsnews].

- **Not run.** NIST IR 8547 is final as of October 2026. Its transition table
  lists RSA, ECDSA and EdDSA as "Deprecated after 2030" and "Disallowed after
  2035".
  Source: [NIST IR 8547][ir8547] and [IR 8547 PDF][ir8547pdf].

- **Not run.** Go 1.24 enables the hybrid X25519MLKEM768 key exchange by
  default when the TLS CurvePreferences setting is nil. Kubernetes built with
  Go 1.24 or later (v1.33 onward) gets it with no Kubernetes setting.
  Source: [Go 1.24 release notes][go124] and [Kubernetes PQC post][k8spqc].

- **Not run.** That key exchange is a choice of key-exchange group. It does
  not change how a certificate is signed. The certificates in this lab are
  signed with ECDSA, which is on the NIST IR 8547 list above.
  Source: [NIST IR 8547][ir8547].

- **Not run.** The JWT-SVID standard lists ML-DSA algorithms among the
  permitted `alg` values.
  Source: [JWT-SVID standard][jwtsvid].

## How it works under the hood

The mechanisms below are the ones behind the lab steps. Read them with
[05.01](../05-security/01-authn-authz-rbac.md) for the API side of identity
and with [11.04](04-service-mesh.md) for the mesh.

### Path validation and name constraints

A verifier builds a chain from the leaf up to a trust anchor and checks each
certificate in it. RFC 5280 path validation checks the signature, the validity
period, the basic constraints and the name constraints. The X509-SVID standard
follows RFC 5280 for this.

Name constraints are enforced by the verifier. A CA's signature shows only
that the CA signed the certificate. Whether the name on it was allowed is
decided when the chain is checked. In this lab neither `openssl ca` (step 2b
of Part 1) nor cert-manager (step 8 of Part 2) refused the outside name. The
verifier did.

The X509-SVID standard adds rules for the leaf. It has exactly one URI SAN,
`cA` false, `digitalSignature` set, and `keyCertSign` and `cRLSign` not set. A
signing certificate is never used to authenticate. Source: [X509-SVID
standard][x509svid].

### Issuing with openssl ca

Step 1 of Part 1 has the offline root sign two intermediates, then go offline.
Step 2 signs leaves from the workload intermediate with `openssl ca`. The
subject of each leaf is only `CN=<name>`. The name that matters is in the SAN
extension, which is where the X509-SVID standard puts the SPIFFE ID.

The lab sets each validity window with the `openssl ca` options `-startdate`
and `-enddate`. Step 2a checks that a leaf inside the permitted names verifies
against the root alone.

### cert-manager issuance

A Certificate is a request for a certificate that cert-manager keeps renewed.
cert-manager works through it in stages, and `cmctl status` prints the state
of each object in the chain.

- The chain trigger notices that a Certificate needs issuing or renewing.
- The key manager makes the private key and stores it for the request.
- The request manager creates a CertificateRequest from that key and the
  names on the Certificate.
- The issuer signs the CertificateRequest. cert-manager stores the result in
  the Secret that the Certificate names.

For ACME issuers, the chain also has an Order and a Challenge for each name.
The debug path is the Certificate, then the CertificateRequest, then those
objects. Step 7 of Part 2 debugs a Certificate whose issuer does not exist
from this chain. Step 7b points it at the issuer that does exist.

The lab's Certificate lasts one hour and renews 50 minutes before it ends
(Part 2, step 4). Step 5 forces a renewal and watches the revision, the serial
and the key change. Source for the field limits: [cert-manager Certificate
usage][cmcert].

### PodCertificateRequest flow

The lab runs this flow in Part 5. In order:

1. The kubelet provisions a key for the Pod and files a PodCertificateRequest
   that carries a stub PKCS#10 CSR in DER form. The spec cannot change after
   creation.
2. The API server checks the signature on the CSR. The `NodeRestriction`
   admission plugin, if enabled, lets a node create only requests that match
   a Pod running on it. Both checks happen before the signer acts.
3. The signer decides. There is no approval phase. It either denies the
   request, or it issues by filling `status.certificateChain`, `notBefore`,
   `notAfter` and `beginRefreshAt`, and sets the Issued condition.
4. The kubelet mounts `credentialbundle.pem` into the Pod. When
   `beginRefreshAt` passes, it files a second request, and the file in the
   Pod changes (Part 5, step 4).
5. A ClusterTrustBundle carries the root, so the workload can check the
   chain it was given.

The spec limits are set by the API. `maxExpirationSeconds` defaults to 86400,
values under 3600 are rejected, and the maximum is 7862400 (91 days). The
`kubernetes.io` signer names are reserved for the project.

The signer's RBAC needs `update` on `podcertificaterequests/status` and `sign`
on `signers`, with `resourceName` set to the signer name or to `domain/*`.
Step 1 of Part 5 gives the signer a ServiceAccount that may sign for one
signer name and nothing else. Step 1b shows the same ServiceAccount refused
for another signer name.

The signer must not trust `unverifiedUserAnnotations`, and it should deny keys
it does not recognise. Source: [PodCertificateRequest reference][pcrref],
[signing requests][csrdoc] and [Kubernetes v1.37 pod certificates][k137pc].

### SPIRE: server, agent and entries

- The SPIRE server holds the signing key for its trust domain. There is one
  server per trust domain.
- An agent runs on each node. It attests the node to the server with
  `k8s_psat`. The agent presents its projected ServiceAccount token, and the
  server checks it with TokenReview. The default audience is `spire-server`.
  An empty clusters map authorises no cluster.
- The agent attests each caller by cgroup membership, which gives the Pod,
  then asks the kubelet. Selectors include `k8s:ns`, `k8s:sa` and
  `k8s:pod-uid`. Cgroup membership is authoritative only for unprivileged
  workloads.
- A registration entry links a parent ID, which is the agent, to the
  selectors a workload must match and to the SPIFFE ID it receives. A
  ClusterSPIFFEID makes the controller manager write those entries. Step 4 of
  Part 6 shows the entry it wrote.
- The agent caches SVIDs and serves them to workloads over a Unix socket,
  the Workload API. Step 5 of Part 6 fetches the X509-SVID from that socket.

Sources: [SPIRE concepts][spireconcepts], [registering
workloads][registering],
[k8s_psat node attestor][k8spsat], [k8s workload attestor][k8swa] and
[ClusterSPIFFEID reference][crdspiffe].

### Ambient ztunnel

In ambient mode, ztunnel runs on each node. The points below come from the
Istio data plane documentation, and step 5 of Part 7 shows the identities
ztunnel logged.

- ztunnel holds one certificate per workload identity on its node.
- It authenticates to the CA with its own identity, and it requests the
  identity of another workload. The CA enforces that permission with a
  Kubernetes ServiceAccount JWT.
- Traffic between workloads is mTLS over HBONE.

Source: [Istio ambient data plane][ambient].

### SVID or ServiceAccount token

Both prove who a caller is. They differ in who checks them, how long they last
and who they are for.

- **Who verifies.** An X509-SVID is checked by path validation against a
  trust bundle, by whoever receives it. A JWT-SVID is checked by its
  validator, which rejects a token that has no `aud`. A ServiceAccount token
  is checked by the apiserver through TokenReview, as in the SPIRE node
  attestation above. For how the API authenticates ServiceAccounts, see
  [05.01](../05-security/01-authn-authz-rbac.md).
- **Lifetime.** An SVID's lifetime is set by the `ttl` and `jwtTtl` fields of
  its ClusterSPIFFEID. A ServiceAccount token expires on the schedule its
  projected volume sets.
- **Audience.** A JWT-SVID must carry an audience, and the standard strongly
  recommends a single one, because it is a bearer token that can be replayed.
  A ServiceAccount token is issued for the audiences its projected volume
  names, and the apiserver checks against them.

Use an SVID for calls between workloads. Use a ServiceAccount token where a
Kubernetes API needs one. For the Secret handling that goes with issued keys,
see [05.04](../05-security/04-secrets-and-cluster-hardening.md). Source:
[JWT-SVID standard][jwtsvid] and [X509-SVID standard][x509svid].

[lep]: https://letsencrypt.org/docs/profiles/
[ocsp]: https://letsencrypt.org/2025/08/06/ocsp-service-has-reached-end-of-life.html
[http01]: https://cert-manager.io/docs/configuration/acme/http01/
[dns01]: https://cert-manager.io/docs/configuration/acme/dns01/
[chal]: https://letsencrypt.org/docs/challenge-types/
[vaultpki]: https://developer.hashicorp.com/vault/docs/secrets/pki
[vaultiss]: https://cert-manager.io/docs/configuration/vault/
[k137pc]: https://kubernetes.io/blog/2026/08/28/kubernetes-v1-37-pod-certificates-and-cluster-trust-bundles/
[pcrref]: https://kubernetes.io/docs/reference/kubernetes-api/certificates/pod-certificate-request-v1/
[csrdoc]: https://kubernetes.io/docs/reference/access-authn-authz/certificate-signing-requests/
[fipsnews]: https://csrc.nist.gov/news/2024/postquantum-cryptography-fips-approved
[ir8547]: https://csrc.nist.gov/pubs/ir/8547/final
[ir8547pdf]: https://nvlpubs.nist.gov/nistpubs/ir/2026/NIST.IR.8547.pdf
[go124]: https://go.dev/doc/go1.24
[k8spqc]: https://www.kubernetes.dev/blog/2025/07/18/pqc-in-k8s/
[jwtsvid]: https://github.com/spiffe/spiffe/blob/main/standards/JWT-SVID.md
[x509svid]: https://github.com/spiffe/spiffe/blob/main/standards/X509-SVID.md
[cmcert]: https://cert-manager.io/docs/usage/certificate/
[spireconcepts]: https://spiffe.io/docs/latest/spire-about/spire-concepts/
[registering]: https://spiffe.io/docs/latest/deploying/registering/
[k8spsat]: https://github.com/spiffe/spire/blob/v1.16.0/doc/plugin_server_nodeattestor_k8s_psat.md
[k8swa]: https://github.com/spiffe/spire/blob/v1.16.0/doc/plugin_agent_workloadattestor_k8s.md
[crdspiffe]: https://github.com/spiffe/spire-controller-manager/blob/main/docs/clusterspiffeid-crd.md
[ambient]: https://istio.io/latest/docs/ambient/architecture/data-plane/

## Production notes

The lab builds the whole chain in one kind cluster, from an offline root to a
mesh identity. A production system keeps the same shape. The lab did not test
several things a production system needs, and the callouts below name them.

> **In production: allow the path through your ingress.** With an ingress
> controller or Gateway, the self check and the ACME server both reach the
> solver through it. Admit its Pods in the solver's NetworkPolicy, and give the
> cert-manager controller egress on port 80 for the self check \[[20]\], \[[22]\].
> This lab has no ingress controller, so cert-manager and Pebble connect to the
> solver Pod directly, and the rule names both. In step 5c, admitting only
> cert-manager passed the self check and failed validation. If the name resolves
> to a Service inside the cluster, the policy engine may match the backend Pod's
> port, not 80. In this lab Pebble's egress rule names 8089, although the URL
> uses port 80.

> **In production: keep the root offline, on hardware.** The lab's root signs
> two intermediates and then is not used again. Its key sits encrypted in a
> directory on the runner, which stands in for an HSM or air-gapped media. The
> root key never enters the cluster. Only the workload intermediate reaches
> cert-manager, as a Secret. Keep the root on a hardware device or an offline
> host, and sign intermediates on a schedule you write down.

> **In production: keep lifetimes short and renew early.** The lab's leaf
> lasts one hour, and ztunnel reports `"leaf_valid_seconds":3600` for the same
> identity. Short lifetimes make revocation needed less often, because a
> stolen certificate expires soon anyway \[[1]\]. Set `renewBefore`, or
> `renewBeforePercentage`, so renewal starts well before expiry. The
> cert-manager page recommends the percentage form to avoid renewal loops
> \[[2]\].

> **In production: alert before expiry, not after it.** Part 2, step 6 reads
> three series from cert-manager's metrics endpoint:
> `certmanager_certificate_expiration_timestamp_seconds`,
> `certmanager_certificate_ready_status` and
> `certmanager_certificate_renewal_timestamp_seconds`. Alert on the first to
> catch a renewal that stopped, as the lab's `expires in 59 minutes`
> calculation does. Alert on the second to catch a Certificate that cannot be
> issued at all.

> **In production: match cert-manager to your Kubernetes version.** The
> cert-manager release page lists 1.21 as supported on Kubernetes 1.33 to 1.36
> \[[3]\]. The lab ran cert-manager 1.21.3 on Kubernetes v1.37.0, which is
> outside that table. Everything in the transcript worked, and that is all it
> shows: this chapter makes no claim that cert-manager 1.21 supports 1.37.
> Istio 1.32 documents support for Kubernetes 1.33 to 1.37 \[[4]\].

> **In production: trust bundles hold roots only, and the default package
> ages.** The lab builds its bundle from root certificates alone, `root.crt`
> and then `root2.crt`, so no intermediate enters it. trust-manager's default
> public CA package is a file that goes stale. Its chart v0.26.0 installs
> trixie 20250419-deb13u1.1 by default, and charts v0.25.0 and earlier install
> a package affected by an emergency distrust \[[5]\]. Read the age of the
> package on a schedule. Part 3, step 5 shows the package image a Pod used by
> name only, because the chart pins it by digest and the Pod carries no tag.
> The tag comes from the comment beside the pinned digest in the values, or
> from listing the tags of the image on its registry and matching the digest.

> **In production: run the trust path highly available.** cert-manager,
> trust-manager, istio-csr and the SPIRE datastore each sit on the path of
> every issuance or every bundle update. If one is down, renewals stop, and a
> Certificate close to expiry becomes an outage. Run each with more than one
> replica, and test a failover before you rely on it. The lab does not test
> failover.

> **In production: the SPIRE agent's namespace is an exception.** The lab
> labels the namespace that holds the SPIRE agent `privileged`. The transcript
> prints `p11-12-spire-system privileged`. Under `restricted`, helm warns that
> the agent uses `host namespaces (hostNetwork=true, hostPID=true)` and that
> the CSI driver is `privileged`. Record the exception in your own registry,
> with its reason and an expiry date. Turn off any optional feature that needs
> the privilege.

> **In production: a signer needs an audit trail and narrow RBAC.** A signer
> issues identities on request, so whoever can call it can mint them. Limit
> each signer to the one signer name it serves, and keep an audit trail of
> every issuance. Kubernetes ships no Pod Certificate signer in core yet, so
> the lab writes its own. The Quick Reference shows the RBAC.

> **In production: plan for certificates you cannot revoke.** Kubernetes has
> no client certificate revocation. Issue 18982, "Support for managing revoked
> certs" \[[6]\], opened in December 2015 and is still open. CIS Kubernetes
> Benchmark item 3.1.1 says client certificates cannot be revoked when a user
> leaves, so they are not suitable for users \[[7]\]. The lab's revocation step
> makes the same point: revocation needs a CRL that every verifier fetches,
> and expiry needs nothing.

> **In production: public certificates get shorter.** The Let's Encrypt
> profiles page says Baseline Requirements limit validity to 100 days from
> March 15, 2027, and to 47 days from March 15, 2029 \[[8]\]. Renewal that a
> person does by hand does not fit those lifetimes, so automate it before the
> first date.

> **On managed Kubernetes, the identity layer changes.** A managed control
> plane moves some of this work to the provider, and the cloud has its own
> workload identity and its own private CA services. This chapter did not run
> either. Read Part 10 ch.03 ([cloud identity][17]) for the workload identity
> side before you decide which parts of this chapter to run yourself.

## Quick Reference

The commands below are the ones the lab ran, copied from its transcript. The
variables (`$NS_PKI`, `$NS_SPS`, `$ZT` and so on) are set in the lab's
environment. Deliberate failures are left out. Every command shows the secure
form.

### Certificates and the chain

Check the Certificate first. Its status shows the revision, the expiry and
when renewal starts.

```bash
kubectl get certificate catalog -n "$NS_PKI" -o jsonpath='revision={.status.revision} notAfter={.status.notAfter} renewalTime={.status.renewalTime}{"\n"}'
```

Then read the cert-manager status, the renewal path and the API health.

```bash
cmctl status certificate catalog -n "$NS_PKI" 2>&1 | sed -n '1,14p'
cmctl renew catalog -n "$NS_PKI"
cmctl check api --wait=2m
```

For ACME, the chain continues into Orders and Challenges. Read those objects,
not the verbose logs, as the troubleshooting guide advises \[[9]\].

```bash
kubectl get challenge -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/'
kubectl get order -n "$NS_PKI" | sed -E 's/shop-[0-9]+-[0-9]+/shop-<n>-<n>/' | awk '{print $1, $2}'
```

Check the leaf's names and lifetime, then check its chain against the root,
with the intermediate passed as untrusted.

```bash
openssl x509 -in catalog.crt -noout -subject -issuer -dates -ext subjectAltName
openssl verify -CAfile root.crt -untrusted int-workload.crt catalog.crt
```

For a Certificate stuck in ACME, read the Challenge's reason and the Order's
state. In the recorded run the Order gave no reason in either fault. Here
`$NS` is `p11-12-acme`:

```bash
kubectl get challenge -n "$NS" -o json | jq -r '.items[].status | "state=\(.state) presented=\(.presented) processing=\(.processing)\nreason: \(.reason)"'
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state) reason=\(.status.reason // "-")"'
```

Once the cause is fixed, this starts issuance without waiting out the backoff:

```bash
cmctl renew shop -n "$NS"
```

### Pod certificates

Read every PodCertificateRequest, with its pod, its ServiceAccount and the
condition each one ended in.

```bash
kubectl get podcertificaterequests -n "$NS_PKI" -o json | jq -r '.items[] | [.spec.podName, .spec.serviceAccountName, ((.status.conditions // []) | map(.type + "/" + .reason) | join(","))] | @tsv'
```

### SPIRE

List the agents the server has attested, then one registration entry.

```bash
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server agent list -socketPath /tmp/spire-server/private/api.sock | sed -E 's#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/^Serial number.*//; /^$/d'
kubectl exec -n "$NS_SPS" spire-server-0 -c spire-server -- /opt/spire/bin/spire-server entry show -socketPath /tmp/spire-server/private/api.sock -spiffeID "spiffe://$TD/ns/$NS_PKI/sa/spire-payments" | sed -E 's/^(Entry ID +:).*/\1 <id>/; s#(k8s_psat/lab/)[0-9a-f-]+#\1<node-uid>#; s/(k8s:pod-uid:).*/\1<uid>/; s/(k8s:pod-name:).*/\1<pod>/; s/(k8s:node-name:).*/\1<node>/; /^Revision|^Hint|^Admin|^Downstream|^Expiration/d'
```

From inside the workload, fetch the X509-SVID into a directory, then validate
a JWT-SVID against the audience the receiving service expects.

```bash
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api fetch x509 -socketPath /spiffe-workload-api/spire-agent.sock -write /svid | sed -E 's/^(Received) [0-9]+ .*/\1 <n> svid after <t>/'
kubectl exec -n "$NS_PKI" spire-payments -c cli -- /opt/spire/bin/spire-agent api validate jwt -audience p11-12-demo -svid "$JWT" -socketPath /spiffe-workload-api/spire-agent.sock | head -1
```

### Mesh

`$ZT` is the ztunnel pod on the node that runs the workload. The command lists
the SVIDs that node proxy holds.

```bash
istioctl ztunnel-config certificates "$ZT.istio-system" 2>&1 | grep -E 'CERTIFICATE|sa/client'
```

### Manifests

A Certificate is a request, not a workload, so the baseline from
[01.01](../01-core-workloads/01-pods.md#baseline) applies to the Pod that
mounts its Secret. The three manifests below are the lab's own. The
Certificate and the signer's ClusterRole with its binding are complete as they
stand. The ClusterSPIFFEID is a fragment: it lacks its two type lines, which
the comment above it gives, because its `{{ }}` template text cannot pass the
guide's manifest checker.

A Certificate with a one-hour life that renews 50 minutes before it ends:

```yaml
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: catalog
  namespace: p11-12-pki
spec:
  secretName: catalog-tls
  duration: 1h
  renewBefore: 50m
  dnsNames:
    - catalog.p11-12.test
  privateKey:
    algorithm: ECDSA
    size: 256
    rotationPolicy: Always
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: p11-12-workload-ca
```

The ClusterSPIFFEID selects Pods and writes the registration entry for them.
`className` must be the class the chart's controller manager watches. Without
it the object is ignored:

```text
# spire-id.yaml: apiVersion spire.spiffe.io/v1alpha1, kind ClusterSPIFFEID.
# A fragment: the metadata and spec of the object, without its two type lines.
metadata:
  name: p11-12-payments
spec:
  className: p11-12-spire-server-spire
  spiffeIDTemplate: "spiffe://{{ .TrustDomain }}/ns/{{ .PodMeta.Namespace }}/sa/{{ .PodSpec.ServiceAccountName }}"
  podSelector:
    matchLabels:
      p11-12/identity: payments
  namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: p11-12-pki
  ttl: 10m
  jwtTtl: 5m
```

The signer's rights take three rules. It reads the requests, it updates their
status, and it signs for one signer name. The `resourceNames` entry is what
stops it signing for any other name. Without it, `sign` covers every signer.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: p11-12-pcr-signer
rules:
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["podcertificaterequests/status"]
    verbs: ["update"]
  - apiGroups: ["certificates.k8s.io"]
    resources: ["signers"]
    resourceNames: ["lab.example.com/p11-12"]
    verbs: ["sign"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: p11-12-pcr-signer
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: p11-12-pcr-signer
subjects:
  - kind: ServiceAccount
    name: pcr-signer
    namespace: p11-12-pki
```

### Short checklist

1. Read the chain from the Certificate down before you read any log.
2. Keep each leaf short-lived, and set renewal well before expiry.
3. Alert on expiry and on ready status, for every Certificate.
4. Verify each leaf against the root, with the intermediate untrusted.
5. Limit each signer to one signer name, and keep an audit trail.
6. Check the chart and the Kubernetes version pair before an upgrade.

## Test your understanding

Try each question before you open the answer. The answers quote the lab's
transcript.

1. **cert-manager issued a Certificate for a name outside the intermediate's
   constraint. Who refuses it, and why does the issuer not stop it?**
    <details><summary>Show answer</summary>

    The verifier refuses it. cert-manager issued it, and the transcript says
    so: `certificate.cert-manager.io/outsider condition met`. The check that
    fails is the chain check: `error 47 at 0 depth lookup: permitted subtree
    violation`. The constraint sits in the intermediate's certificate, so any
    verifier that walks the chain applies it, whether or not the issuer did.
    The issuer is not the last line of defence.

    </details>

2. **The workload intermediate's key leaks. What do `CA:TRUE, pathlen:0` and
   the name constraints stop?**
    <details><summary>Show answer</summary>

    The transcript shows `CA:TRUE, pathlen:0`, then `Permitted:` with
    `DNS:p11-12.test` and `URI:lab.example.com`. Path length 0 means the
    intermediate cannot sign another CA below it. The permitted names limit the
    leaves an attacker can mint with the key. Inside those names the attacker
    can still mint leaves, so the leak still needs a rotation. The lab checked
    the refusal with openssl only: `error 47 at 0 depth lookup: permitted
    subtree violation`.

    </details>

3. **The signer ClusterRole grants `sign` on `signers` with no
   `resourceNames`. What would that allow, given the `false` for
   `lab.example.com/other`?**
    <details><summary>Show answer</summary>

    The lab ran `sar lab.example.com/p11-12 sign signers`, which printed
    `true`, and `sar lab.example.com/other sign signers`, which printed
    `false`. The `false` comes from the `resourceNames` entry. Remove it, and
    the same ServiceAccount would get `true` for `lab.example.com/other`. It
    could then ask for signatures under any signer name, including one another
    team owns. The lab shows only the `false`. The wider grant follows from how
    RBAC treats a rule with no resource names.

    </details>

4. **Audience validation passes. What does it not stop?**
    <details><summary>Show answer</summary>

    It stops the token being used at the wrong service. The transcript shows
    `SVID is not valid: expected audience in ["p11-12-other"]
    (audience=["p11-12-demo"])`. It does not stop a stolen token replayed to
    the service it names. The lab's token carries `"aud":["p11-12-demo"]` and
    `"lifetime_seconds":300`, and the check printed `SVID is valid.` A JWT-SVID
    is a bearer token, and the JWT-SVID standard \[[10]\] warns that it is open
    to replay. Keep its lifetime short, and bind each token to one audience.

    </details>

5. **The lab matches the ztunnel SVID to cert-manager by serial number. Why
   that, and what does the match prove?**
    <details><summary>Show answer</summary>

    ztunnel's config dump does not give the certificate as PEM, so the lab
    cannot read the leaf from the proxy directly. It compares serials instead.
    The transcript shows
    `ztunnel serial: 55247110C3C3814EE30701EFA746E73707DCF078` and
    `cert-manager serial: 55247110C3C3814EE30701EFA746E73707DCF078`. The
    match proves that the leaf ztunnel holds for
    `spiffe://cluster.local/ns/p11-12-mesh/sa/client` is the certificate
    cert-manager issued, from `issuer=O=p11-12 lab, CN=p11-12 mesh
    intermediate`. It does not prove that ztunnel holds the matching private
    key. A serial number identifies a certificate, not a key.

    </details>

6. **A Challenge is pending, and its reason is a self check timeout. Has
   Pebble been asked to validate the name?**
    <details><summary>Show answer</summary>

    No. cert-manager runs the self check before it asks the ACME server to
    validate \[[18]\]. The self check is cert-manager's own GET request to the
    solver's name, and it timed out, so the Challenge stays pending. Look at
    the route from cert-manager to the solver: the NetworkPolicy, the
    `ingressClassName` and DNS.

    </details>

7. **The policy is fixed, and 60 seconds later the Certificate is still False
   with the Order invalid. Why, and what do you run?**
    <details><summary>Show answer</summary>

    The Certificate is in backoff. The failed issuance set
    `failedIssuanceAttempts` to 1 and recorded a `lastFailureTime`, and the
    next try waits at least 1 hour by default. Changing the policy does not
    skip that wait. Run `cmctl renew shop -n "$NS"`, which starts issuance
    now. The recorded run shows the wait for `condition=Ready` succeed after
    that.

    </details>

## Further reading

- cert-manager documentation \[[11]\], with its release support table \[[3]\].
- SPIRE concepts \[[12]\], for the server, the agent and the registration
  entries.
- The PodCertificateRequest v1 reference \[[13]\], for the fields a signer
  reads and the rules on unknown keys.
- The Kubernetes v1.37 blog post on pod certificates and cluster trust
  bundles \[[14]\], for the feature's status and its lifetime limits.
- The X509-SVID standard \[[15]\] and the JWT-SVID standard \[[10]\], for what a
  valid SVID must carry.
- The OWASP Non-Human Identities Top 10 2025 \[[16]\], for the identity risks
  that certificates and tokens create, such as long-lived secrets and
  offboarding.
- cert-manager's page on ACME Orders and Challenges \[[18]\], for the states
  and the self check.
- The cert-manager ACME troubleshooting guide \[[19]\], for reading Challenge
  reasons and why deleting one does not help.
- The HTTP-01 solver settings \[[20]\], for `ingressClassName` and how the
  solver is exposed.
- The cert-manager FAQ \[[21]\], for the issuance backoff and `cmctl renew`.
- cert-manager's best-practice page \[[22]\], for the NetworkPolicy rules its
  own Pods need, including egress for the HTTP-01 self check.

[run-5a-5g]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/51187144593
[1]: https://developer.hashicorp.com/vault/docs/secrets/pki
[2]: https://cert-manager.io/docs/usage/certificate/
[3]: https://cert-manager.io/docs/releases/
[4]: https://istio.io/latest/docs/releases/supported-releases/
[5]: https://cert-manager.io/docs/trust/trust-manager/
[6]: https://github.com/kubernetes/kubernetes/issues/18982
[7]: https://tenable.com/audits/items/CIS_Kubernetes_v1.23_v1.0.1_Level_1_Master.audit:d21d4a746a494fe16227b8a7328bb4da
[8]: https://letsencrypt.org/docs/profiles/
[9]: https://cert-manager.io/docs/faq/troubleshooting/
[10]: https://github.com/spiffe/spiffe/blob/main/standards/JWT-SVID.md
[11]: https://cert-manager.io/docs/
[12]: https://spiffe.io/docs/latest/spire-about/spire-concepts/
[13]: https://kubernetes.io/docs/reference/kubernetes-api/certificates/pod-certificate-request-v1/
[14]: https://kubernetes.io/blog/2026/08/28/kubernetes-v1-37-pod-certificates-and-cluster-trust-bundles/
[15]: https://github.com/spiffe/spiffe/blob/main/standards/X509-SVID.md
[16]: https://owasp.github.io/www-project-non-human-identities-top-10/2025/top-10-2025
[17]: ../10-cloud-and-managed-kubernetes/03-cloud-identity.md
[18]: https://cert-manager.io/docs/concepts/acme-orders-challenges/
[19]: https://cert-manager.io/docs/troubleshooting/acme/
[20]: https://cert-manager.io/docs/configuration/acme/http01/
[21]: https://cert-manager.io/docs/faq/
[22]: https://cert-manager.io/docs/installation/best-practice/
