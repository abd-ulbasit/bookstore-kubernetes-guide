# API security and DAST beyond the baseline

> The pod baseline limits what a container can do to its node. It does not
> know whether a signed-in customer may read a given order. The chapter
> attacks a lab-only service for BOLA, BFLA, mass assignment, an unbounded page
> size and four JWT flaws, fixes each, then runs Nuclei, Schemathesis and a ZAP
> active scan to show what each finds, and what none of them finds without two
> users.

**Estimated time:** ~40 min read · ~15 min hands-on (the lab is scripted; the
recorded run took about 5 minutes)

**Tier:** A, run on a GitHub Actions runner. Run the lab only on machines and
clusters you own.

**Prerequisites:** [Part 05 ch.01](../05-security/01-authn-authz-rbac.md):
least-privilege RBAC · [Part 05 ch.02](../05-security/02-pod-security.md):
the pod baseline · [Part 07 ch.03][ch07-03]: the pipeline, its ZAP baseline
step and the Scorecard reading · [Part 13 ch.04][ch13-04]: the JWT checks the
mesh runs

**You'll know after this:**

- say why a mesh JWT policy cannot make a per-object check, and write the
  check in the handler that owns the data
- tell BOLA, BFLA and mass assignment apart by the request that shows each
- list what a code-level JWT verifier checks, and show how alg none, key
  confusion and a guessable HMAC secret each forge a token
- run Schemathesis with two users, so a check can compare them
- write a ZAP Automation Framework plan, and say why it still misses BOLA
- choose among ZAP, Nuclei and Schemathesis for a given question

<!-- tags: security, api-security, dast, owasp-api-top-10, jwt, zap, nuclei, schemathesis, bola, devsecops -->

## Why this exists

Part 05 teaches the pod baseline and the cluster's authentication and RBAC.
Part 13 puts a real identity provider and a service mesh in front of the
bookstore. Those layers answer questions about the caller: who they are, and
whether the token they present verifies. The pipeline already runs a ZAP
baseline step, covered in [07.03][ch07-03-zap] at step 11. None of these
layers answers the question an API most often gets wrong: may this caller use
this function, this object or this field?

The OWASP API Security Top 10 (2023) names those failures. Its list includes
API1 Broken Object Level Authorization (BOLA), API3 Broken Object Property
Level Authorization (previously named Mass Assignment), API4 Unrestricted
Resource Consumption and API5 Broken Function Level Authorization (BFLA).
The [OWASP list](https://api-security.owasp.org/editions/2023/en/0x11-t10)
is the reference for the names. This chapter takes those four in turn. It
then covers JWT forgery, which goes around the token check, and the scanner
gap that lets a clean report hide an authorization flaw.

The lab service is a stand-in written for this chapter. It is not the guide's
orders service from the capstone. Its routes exist to show each flaw once.
Every scan in the lab targets 127.0.0.1 through a `kubectl port-forward`, and
nothing is scanned at a shared address. The weak build carries the full pod
baseline, so the flaw is in the code and not in the pod spec. That is why the
weak build needs no insecure-on-purpose marker. The code-level flaw classes
that are not about authorization, such as injection and server-side request
forgery, belong to [18.06](06-application-security-for-platform-engineers.md).

## Mental model

Authentication is not authorization. Authentication answers who the caller
is. The mesh checks that the token verifies, within the 60 s clock skew set in
[13.04][ch13-04]. A request that fails is refused before it reaches the code.
That proves the token is real and was issued to someone. It cannot know
that order 1002 belongs to bob. Only the service that owns the order can
check that, because only it reads the owner from the record.

A mesh policy can match a path, a method or a claim. It cannot read the row.
So a JWT policy can make the first question true for every route, and it
cannot make the third question true at all.

For every request, the server should be able to answer five questions, in
this order:

1. Who is calling? The token verifies and names a subject.
2. May this caller use this function? (BFLA)
3. May this caller touch this object? (BOLA)
4. May this caller set this property? (mass assignment)
5. How much may this caller ask for? (resource consumption)

The first question belongs to the mesh and the token verifier. The other four
belong to the application. A check that answers one of them says nothing about
the others. A request can pass question 1 and fail question 3, and the
response will look normal to a scanner that only sees a 200.

The three failures below look alike from outside, and they are told apart by
the request that shows each one. In BOLA, a user with a valid token asks for
an object id that belongs to someone else. In BFLA, a user asks for a
function their role does not grant, such as an admin list or a delete.
In mass assignment, a user sends a write with a property they should not
control, such as an `isAdmin` or a `price` field, that the server copies into
the record.

## Threats and controls

Each threat below is specific to API code. The pod-level threats are in
Part 05 and are not repeated here.

| Threat | Control taught here | Deeper |
|---|---|---|
| BOLA (API1): another's object | Owner check per handler | [05.01][ch05-01] |
| BFLA (API5): a function | Role check from server data | [05.01][ch05-01] |
| Mass assignment (API3) | Allow-list of writable fields | [API3][owasp-api3] |
| Unbounded requests (API4) | Page-size cap and body cap | [13.07][edge] |
| Token forgery | Fixed algorithm, key, claims | [RFC 8725][rfc-8725] |
| A WAF as the only answer | The checks in the handler | [13.07][edge] |
| A clean scan, broken authz | Two-user Schemathesis run | [Checks][st-checks] |

Each row in words. BOLA is a caller reading or changing another user's object
by id, and the control is an owner check against the token subject. BFLA is a
caller reaching a function their role does not grant, and the control is a
role check from the server's own record of the caller, never a claim the
client sends. Mass assignment is a write that sets a property the client
should not control, and the control is an allow-list with every other field
refused. Unbounded requests ask for more than the service should return, and
the controls are page-size validation and a body cap in the app, with a per-IP
limit at the edge as an addition. Token forgery is a token accepted with an
unsigned or re-keyed signature, and the control is a verifier that fixes the
algorithm, the key and the claims it accepts. A WAF matches attack payloads
and a rate limit counts requests, and none of the hand-made attacks in steps 9
to 23 carries a payload or repeats a request. A scanner can report clean while
authorization is broken, and a two-user Schemathesis run tests one user's
object with another user's token.

Each control is shown working in the sections that follow, with the request
that the control refuses. The same sections show the flaw in the weak build,
labelled as deliberate.

The token row is the one to read first. A verifier that takes the algorithm
from the token header lets the token choose its own check. RFC 8725 asks
libraries to let the caller name the set of algorithms they accept, and to
reject any other. The fixed verifier does that, and it checks the key and the
claims as well.

## Diagrams

### Request path

Every request to the API passes the mesh JWT check first. A request with a
token the mesh rejects does not reach the app. A request with no token is not
a failed check: as in [13.04][ch13-04], it passes through and the mesh
authorization policy answers 403. The app then runs its own
checks, in the order below. The app's checks map to entries in the OWASP API
Security Top 10 (2023). The later steps show which of them each build runs.

```mermaid
flowchart TD
    A["Request with bearer token"] --> B{"Mesh JWT check"}
    B -- "rejected" --> X1["Refused at mesh"]
    B -- "accepted" --> C["App verifies token"]
    C --> D{"Function check, API5"}
    D -- "no" --> X2["Refused"]
    D -- "yes" --> E{"Object check, API1"}
    E -- "no" --> X3["Refused"]
    E -- "yes" --> F{"Property check, API3"}
    F -- "no" --> X4["Refused"]
    F -- "yes" --> G{"Limit check, API4"}
    G -- "no" --> X5["Refused"]
    G -- "yes" --> H["Handler runs"]
```

The function check asks whether the caller's role may call the route. The
object check asks whether the record belongs to the caller. The property
check allows only the fields the client may set. The limit check bounds page
size and body size.

### The three builds

The lab deploys three builds of the same Bookstore API into one namespace.
The host-side tools reach them only through `kubectl port-forward`, bound to
`127.0.0.1`. No scanner talks to a pod network address directly.

```
 Host: Linux amd64, Docker, Java 17 or later

   Nuclei        Schemathesis        ZAP
     |                |                |
     +----------------+----------------+
                      |
          kubectl port-forward, one per build
                 bound to 127.0.0.1 only
                      |
 ---------------------|----------------------------------------
 kind cluster, namespace p18-07-api (restricted, default-deny)

   Service api-weak    -->  Deployment api-weak     (weak build)
   Service api-fixed   -->  Deployment api-fixed    (fixed build)
   Service api-legacy  -->  Deployment api-legacy   (legacy build)
```

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/18-07.sh](../examples/security-lab/labs/18-07.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-07.sh`.
It needs Linux on amd64 and a `kind-` context on a cluster you own.

The lab uses its own namespace, `p18-07-api`, and never the `bookstore`
namespace. The namespace is labelled `restricted`. The weak build is weak in
its application code. Its pod is still set up to the baseline, so a
restricted pod can still run a flawed API.

### Lab header

- **Tier:** A. One kind cluster with one node, run from a workflow on a
  GitHub Actions runner.
- **Run:** the [workflow run][lab-run] (attempt 1, the third run on the
  runner).
- **Cluster:** kind v0.33.0 with Kubernetes v1.37.0. kubectl v1.37.2.
- **Runner:** Ubuntu 26.04.1 LTS, 4 vCPU, about 16 GiB of memory, Docker
  29.4.2.
- **Tools:** Nuclei v3.11.1 and ZAP 2.17.1, each downloaded and checked
  against its published SHA-256. Schemathesis 4.35.3, pulled by image digest.
  The service image is `node:24.24.0-alpine`, pinned by digest.
- **Cloud:** nothing runs on a cloud account.
- **Time:** about 5 minutes on the runner.

The lab runs only against a kind cluster that you own. Do not point it at a
cluster you do not control. It needs Linux amd64 with Docker, and Java 17 or
later for ZAP, which the
[ZAP download page](https://www.zaproxy.org/download/) requires on Linux.
The tools are Linux amd64 downloads, and Schemathesis runs with host
networking, so the script does not run on a Mac.

**What did not work the first time.**

- Run 1 lost the fixed build. An oversized request body made the server
  destroy the socket and crash the pod, so every later step against the fixed
  build returned `000`. The server now drains the body and answers `413`, and
  it logs an uncaught exception instead of exiting.
- Run 2's transcript failed the repository's leak check, which read the Java
  build number `25.0.5.1` as an IPv4 address. The script now prints only the
  Java specification version.
- One expectation did not hold. The plan was that fuzzing the API would lift
  the `Fuzzing 0` that [07.03][ch07-03] records. The Scorecard check does not
  look for API fuzzers, so Schemathesis closes the API-fuzzing gap in
  substance and leaves the score alone. [The Schemathesis
  section](#schemathesis-with-two-users) has the detail.

### Set up the lab

Run the steps in order in one shell. The lab script
(`examples/security-lab/labs/18-07.sh`) recorded this run and sets the
variables the steps use, such as `WEAK`, `FIXED`, `LEGACY`, `PY`, `ALICE` and
`LEGACY_SECRET`. The captured steps do not show how those are set, so run the
lab script rather than setting them by hand.

**Step 1: check the kubectl context.** The step checks that the current
context starts with `kind-`. The lab only runs against a kind cluster.

<!-- gate: output -->
```
context starts with kind-, going on
```

**Step 2: check for a leftover namespace.** The step makes sure no lab
namespace is left from an earlier run. If one is, the step waits for it to
go before it continues.

<!-- gate: output -->
```
none left
```

**Step 3: download the scanners and check each one.** Each download is
checked against a SHA-256 digest, and three values appear. The
published digest comes from the release's own checksum file. The pinned digest
is the value written into the lab, which was set by hand from the published
one. The computed digest is what the file you downloaded actually hashes to.
The script enforces pinned against computed: the unzip runs only when the
computed digest equals the pinned one. The published value is printed for
Nuclei so that you can see the pin matches it, and the script does not compare
it in code. The helper `sha_of` is part of the lab script.

For Nuclei, the published digest is in `nuclei_3.11.1_checksums.txt`. Its
release is at
[Nuclei v3.11.1][nuclei-release].

```bash
curl -fsSL -o nuclei.zip https://github.com/projectdiscovery/nuclei/releases/download/v3.11.1/nuclei_3.11.1_linux_amd64.zip
curl -fsSL -o nuclei_checksums.txt https://github.com/projectdiscovery/nuclei/releases/download/v3.11.1/nuclei_3.11.1_checksums.txt
echo "published: $(grep linux_amd64.zip nuclei_checksums.txt | cut -d' ' -f1)"
echo "pinned:    ea63d4ae232808cd7c6bc00d0142428e231fab59dae01042246097d195835ab6"
echo "computed:  $(sha_of nuclei.zip)"
[ "$(sha_of nuclei.zip)" = "ea63d4ae232808cd7c6bc00d0142428e231fab59dae01042246097d195835ab6" ] && unzip -oq nuclei.zip nuclei && ./nuclei -version 2>&1 | grep -o 'v[0-9.]*' | head -1
```

<!-- gate: output -->
```
published: ea63d4ae232808cd7c6bc00d0142428e231fab59dae01042246097d195835ab6
pinned:    ea63d4ae232808cd7c6bc00d0142428e231fab59dae01042246097d195835ab6
computed:  ea63d4ae232808cd7c6bc00d0142428e231fab59dae01042246097d195835ab6
v3.11.1
```

For ZAP, the lab reads the published digest from `ZapVersions.xml` in the ZAP
version repository, which lists a SHA-256 for each release archive. The same
step also prints the Java specification version that ZAP will run on.

```bash
curl -fsSL -o zap.tar.gz https://github.com/zaproxy/zaproxy/releases/download/v2.17.1/ZAP_2.17.1_Linux.tar.gz
curl -fsSL https://raw.githubusercontent.com/zaproxy/zap-admin/master/ZapVersions.xml | grep -A3 'ZAP_2.17.1_Linux.tar.gz' | grep -o 'SHA-256:[0-9a-f]*'
echo "pinned:    SHA-256:422ef5424c291a6ed7154894e83df3f4e6fbad511465c0ceaf0fc47b0eb24a58"
echo "computed:  SHA-256:$(sha_of zap.tar.gz)"
[ "$(sha_of zap.tar.gz)" = "422ef5424c291a6ed7154894e83df3f4e6fbad511465c0ceaf0fc47b0eb24a58" ] && tar -xzf zap.tar.gz && ls -d ZAP_2.17.1
java -XshowSettings:properties -version 2>&1 | grep 'java.specification.version'
```

<!-- gate: output -->
```
SHA-256:422ef5424c291a6ed7154894e83df3f4e6fbad511465c0ceaf0fc47b0eb24a58
pinned:    SHA-256:422ef5424c291a6ed7154894e83df3f4e6fbad511465c0ceaf0fc47b0eb24a58
computed:  SHA-256:422ef5424c291a6ed7154894e83df3f4e6fbad511465c0ceaf0fc47b0eb24a58
ZAP_2.17.1
    java.specification.version = 25
```

The recorded run had Java 25 on the runner. Java 17 or later is what the lab
needs.

**Step 4: the namespace, labelled `restricted`, with a default-deny policy
and a ServiceAccount.** The namespace enforces, audits and warns at the
`restricted` level, as described in
[Pod Security](../05-security/02-pod-security.md). The NetworkPolicy selects
every pod and allows no traffic in or out until a later policy allows it. The
ServiceAccount `api` turns off automounting of its API token, so no pod gets a
token it does not need. For the baseline fields, see
[01.01](../01-core-workloads/01-pods.md#baseline).

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-07-api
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
  namespace: p18-07-api
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: api
  namespace: p18-07-api
automountServiceAccountToken: false
```

```bash
kubectl apply -f namespace.yaml
```

<!-- gate: output -->
```
namespace/p18-07-api created
networkpolicy.networking.k8s.io/default-deny created
serviceaccount/api created
```

**Step 5: the identity provider inputs.** The lab makes a throwaway RSA key
pair for this run. Only the public key is mounted into the services, in the
ConfigMap `api-keys`. The code of the API is mounted from the ConfigMap
`api-code`. The weak shared secret goes into the Secret `legacy-hmac`, so it
is never written into a manifest. The three commands read the lab's `app/` and
`keys/` files and the `LEGACY_SECRET` variable.

```bash
kubectl -n p18-07-api create configmap api-code --from-file=server.js=app/server.js --from-file=openapi.json=app/openapi.json
kubectl -n p18-07-api create configmap api-keys --from-file=public.pem=keys/public.pem
kubectl -n p18-07-api create secret generic legacy-hmac --from-literal=secret="$LEGACY_SECRET"
```

<!-- gate: output -->
```
configmap/api-code created
configmap/api-keys created
secret/legacy-hmac created
```

**Step 6: deploy the weak build, the fixed build and the legacy build.** The
weak build's Deployment is shown in full. It carries the baseline: a
dedicated ServiceAccount with automounting off, `runAsUser` and `runAsGroup`
at 1000 (the UID the image's `node` user has), `RuntimeDefault` seccomp, no
privilege escalation, a read-only root filesystem, all capabilities dropped,
requests and a memory limit, and writes only to the `emptyDir` at `/tmp`. The
image is pinned by digest. `fsGroup` is left out, because no volume here
needs it.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api-weak
  namespace: p18-07-api
  labels:
    app.kubernetes.io/name: api-weak
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: api-weak
  template:
    metadata:
      labels:
        app.kubernetes.io/name: api-weak
    spec:
      serviceAccountName: api
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: node:24.24.0-alpine@sha256:0b019592717d952c939500c73f855a8441f7b6d0b9ad4b4cdcaf086c7de477c4
          command: ["node", "/app/server.js"]
          env:
            - name: MODE
              value: weak
            - name: AUTH
              value: rs256
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /healthz
              port: http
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
            - name: tmp
              mountPath: /tmp
            - name: code
              mountPath: /app
              readOnly: true
            - name: keys
              mountPath: /keys
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: code
          configMap:
            name: api-code
        - name: keys
          configMap:
            name: api-keys
---
apiVersion: v1
kind: Service
metadata:
  name: api-weak
  namespace: p18-07-api
spec:
  selector:
    app.kubernetes.io/name: api-weak
  ports:
    - name: http
      port: 8080
      targetPort: http
```

The three manifests come from one template, the `deploy_yaml` function in
[the lab script][lab-script], and the lab script writes them to a temporary
work directory, so there is no lab directory to copy them from. They differ
only in the name and in the `env` block. The fixed build sets `MODE` to
`fixed` and leaves `AUTH` at `rs256`:

```yaml
          env:
            - name: MODE
              value: fixed
            - name: AUTH
              value: rs256
```

The legacy build keeps the weak `MODE`, signs with HS256, and reads its shared
secret from the `legacy-hmac` Secret that step 5 created:

```yaml
          env:
            - name: MODE
              value: weak
            - name: AUTH
              value: hs256
            - name: HS_SECRET
              valueFrom:
                secretKeyRef:
                  name: legacy-hmac
                  key: secret
```

Apply all three together:

```bash
kubectl apply -f api-weak.yaml -f api-fixed.yaml -f api-legacy.yaml
```

<!-- gate: output -->
```
deployment.apps/api-weak created
service/api-weak created
deployment.apps/api-fixed created
service/api-fixed created
deployment.apps/api-legacy created
service/api-legacy created
```

Wait for the three Deployments to become Available, then check the pods:

```bash
kubectl -n p18-07-api wait --for=condition=Available deployment --all --timeout=240s
kubectl -n p18-07-api get pods
```

<!-- gate: output -->
```
deployment.apps/api-fixed condition met
deployment.apps/api-legacy condition met
deployment.apps/api-weak condition met
NAME                          READY   STATUS    RESTARTS   AGE
api-fixed-66c9798964-4f57v    1/1     Running   0          14s
api-legacy-668779b46c-jxlx2   1/1     Running   0          14s
api-weak-8fb976dc6-kg7j5      1/1     Running   0          14s
```

Each pod shows `1/1` ready. The weak pod runs as UID 1000, which you can
confirm from inside it:

```bash
kubectl -n p18-07-api exec deploy/api-weak -- id
```

<!-- gate: output -->
```
uid=1000(node) gid=1000(node) groups=1000(node)
```

**Step 7: reach each build through port-forward.** Each build is reached
through `kubectl port-forward`, bound to `127.0.0.1` only. The captured steps
do not print the port-forward commands, so take them from the lab script.
The loop below uses `WEAK`, `FIXED` and `LEGACY`, the local URLs for the three
builds. It checks that each build answers its health endpoint.

```bash
for u in $WEAK $FIXED $LEGACY; do curl -s $u/healthz; echo; done
```

<!-- gate: output -->
```
{"status":"ok"}
{"status":"ok"}
{"status":"ok"}
```

A healthy answer shows that the build is up and reachable. It says nothing
about whether the build is secure. The later steps test that.

**Step 8: look at the tokens the identity provider issues.** The lab decodes
the token alice holds, with the helper behind `$PY`. It prints the header and
the claims. It does not print the signature, and you should not paste a full
token into a log or a ticket.

```bash
$PY decode "$ALICE"
```

<!-- gate: output -->
```
{"alg":"RS256","typ":"JWT","kid":"lab-key-1"}
{"iss":"https://idp.lab.invalid/realms/bookstore","aud":"bookstore-api","sub":"alice","iat":1796935609,"exp":1796939209}
```

The header says the token is RS256, signed with the key named `lab-key-1`.
The claims name the issuer, the audience `bookstore-api`, the subject `alice`,
and the issue and expiry times, `iat` and `exp`. The API has to check these
claims, not just the signature. [RFC 8725][rfc-8725] covers validating the
issuer, subject and audience. The attack steps start from this setup.

### Broken object-level authorization (BOLA)

The OWASP API list calls this API1:2023. The flaw needs no stolen credential
and no bug in the login. The caller has a valid token, the server checks that
the caller is signed in, and then it returns whatever record the client names.
The record's owner is never compared with the caller.

The lab's weak build shows the flaw. Step 9 is deliberate: alice asks the weak
build for bob's order, then for her own. The variables are the ones set up in
step 7 (the port-forwards) and step 8 (the tokens).

```bash
curl -s -H "Authorization: Bearer $ALICE" $WEAK/api/orders/1002
echo
curl -s -H "Authorization: Bearer $ALICE" $WEAK/api/orders/1001
```

<!-- gate: output -->
```
{"id":1002,"owner":"bob","items":["The Phoenix Project"],"total":31,"status":"paid"}
{"id":1001,"owner":"alice","items":["Kubernetes in Action"],"total":42.5,"status":"paid"}
```

Alice gets bob's order 1002 with a 200. The token is valid and the order
exists, so the weak build answers. Nothing in the path asks whether alice may
read order 1002.

The fixed build answers the same request differently. Step 10 sends the same
two requests to the fixed build, with `-w` added so the status code prints
after each body.

```bash
curl -s -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" $FIXED/api/orders/1002
curl -s -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" $FIXED/api/orders/1001
```

<!-- gate: output -->
```
{"error":"not found"} [404]
{"id":1001,"owner":"alice","items":["Kubernetes in Action"],"total":42.5,"status":"paid"} [200]
```

Order 1002 now gets a 404 for alice. Her own order 1001 still gets a 200.

Step 11 shows the check, as the one source file holds it for both builds. The
grep prints the handler that reads one order, and the lines after the match
use `-` where the match uses `:`.

```bash
grep -n "const o = orders\[g\[1\]\]" -A3 app/server.js
```

<!-- gate: output -->
```
174:    const o = orders[g[1]];
175-    if (!o) return send(res, 404, { error: 'not found' });
176-    if (MODE === 'fixed' && o.owner !== me.id) return send(res, 404, { error: 'not found' });
177-    return send(res, 200, o);
```

Line 176 is the whole fix. `o.owner` is the owner stored on the order. `me.id`
is the subject of the caller's token. When the two differ, the build answers
as though the order does not exist. Line 175 handles an id that is not in the
store, and the weak build has the same line. The only difference between the
builds is the owner comparison on line 176.

Why 404 and not 403? A 403 for order 1002 tells alice that the order exists
and belongs to someone else. She can walk through ids and map which ones are
taken. A 404 for an order she may not read is the same answer she gets for an
id that does not exist, so the ids cannot be probed. The OWASP prevention text
for API1 asks for an authorization check on every function that takes client
input to reach a record, plus tests that prove the check holds. Its text also
says random GUIDs are preferred for IDs. Random ids make guessing harder, and
they are worth using. They are not the fix. An id that leaks, from a log, a
shared link or another endpoint, still reaches the record on the weak build.
The fix is the owner check in every such function.

Source: [OWASP API1:2023, Broken Object Level Authorization][owasp-api1]

### Broken function-level authorization (BFLA)

The OWASP API list calls this API5:2023. Where BOLA asks whether the caller
may read this record, BFLA asks whether the caller may use this function at
all. An admin function reached by a customer token is the usual case.

Step 12 is deliberate. A customer token lists the admin orders and then
deletes order 1003, both on the weak build.

```bash
curl -s -o /dev/null -w 'admin list as alice: %{http_code}\n' -H "Authorization: Bearer $ALICE" $WEAK/api/admin/orders
curl -s -X DELETE -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" $WEAK/api/admin/orders/1003
```

<!-- gate: output -->
```
admin list as alice: 200
{"deleted":1003} [200]
```

Alice is a customer, and the weak build still lists the admin orders for her
and deletes one. The token proves that she signed in. The build never checks
what she is allowed to do.

Step 13 sends the same calls to the fixed build, first as alice and then as
carol. The fixed build checks the role the server holds for the caller, not a
role the client sends. Carol is the admin in this lab.

```bash
curl -s -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" $FIXED/api/admin/orders
curl -s -o /dev/null -w 'admin list as carol: %{http_code}\n' -H "Authorization: Bearer $CAROL" $FIXED/api/admin/orders
```

<!-- gate: output -->
```
{"error":"admin only"} [403]
admin list as carol: 200
```

Alice gets a 403 on the admin list. Carol gets a 200 for the same path. The
role decides the answer, and the role comes from the server. A role claim
inside a token is only as trustworthy as the token's signature, and a client
that can change its own token can change that claim. The server should look
the role up itself.

The OWASP prevention text for API5 asks for deny by default, explicit grants
to roles, and authorization checks on administrative functions inside a
regular controller. The weak build has no role check on either
admin call in step 12. The fixed build refuses alice on the admin list in
step 13. Each admin route needs its own check, and the delete is an admin
route too.

Source: [OWASP API5:2023, Broken Function Level Authorization][owasp-api5]

### Mass assignment

The OWASP API list names this API3:2023, Broken Object Property Level
Authorization. The 2023 edition lists mass assignment as its earlier name. The
flaw is a request that sets fields the client should never control. A profile
update that accepts a whole JSON object and writes every key to the stored
record is the usual form. The record then holds the role, the credit or the id
as the client sent them.

Step 14 is deliberate. Alice patches her profile with a role and a credit
balance, then reads the profile back. The second command is a GET with the
same token.

```bash
curl -s -X PATCH -H "Authorization: Bearer $ALICE" -d '{"name":"Alice","role":"admin","credit":1000000}' $WEAK/api/me
echo
curl -s -H "Authorization: Bearer $ALICE" $WEAK/api/me
```

<!-- gate: output -->
```
{"id":"alice","name":"Alice","nickname":"ali","role":"admin","credit":1000000}
{"id":"alice","name":"Alice","nickname":"ali","role":"admin","credit":1000000}
```

The read-back shows the role as admin and the credit as 1000000. The write
stuck. Alice has made herself an admin and given herself a balance, with one
ordinary profile call.

Step 15 sends the same PATCH to the fixed build, then a second PATCH that sets
only the nickname. The fixed build accepts an allow-list of fields and refuses
the others.

```bash
curl -s -X PATCH -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" -d '{"name":"Alice","role":"admin","credit":1000000}' $FIXED/api/me
curl -s -X PATCH -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" -d '{"nickname":"ali2"}' $FIXED/api/me
```

<!-- gate: output -->
```
{"error":"unknown or read-only field: role"} [400]
{"id":"alice","name":"Alice","nickname":"ali2","role":"customer","credit":0} [200]
```

The first request gets a 400 that names `role`. The second request changes the
nickname and gets a 200, and the profile it returns still shows role customer
and credit 0. The PATCH handler in the lab script validates every field before
it applies any, so the refused request changed nothing.

An allow-list is the control here. The fixed build names the fields a client
may set and refuses anything else, rather than trying to find the bad fields
in a list of banned ones. The OWASP text for API3 says to allow changes only
to properties the client should update. Any field that the server sets, such
as role, credit, id or an owner, is off the list for clients by default.

Source: [OWASP API3:2023][owasp-api3], Broken Object Property Level
Authorization

### Unrestricted resource consumption

The OWASP API list calls this API4:2023. An API that returns a list has a
size. If a client can set that size, one request can take the server's memory,
its bandwidth or its database time. Request bodies have a size too, and a
server that reads any body it is sent can be made to read far more than it
needs.

Step 16 is deliberate. One request asks the weak build for 200000 books. A
second request asks for 20, and the sizes are printed for both.

```bash
curl -s -o /dev/null -w 'status %{http_code}, %{size_download} bytes\n' -H "Authorization: Bearer $ALICE" "$WEAK/api/books?limit=200000"
curl -s -o /dev/null -w 'status %{http_code}, %{size_download} bytes\n' -H "Authorization: Bearer $ALICE" "$WEAK/api/books?limit=20"
```

<!-- gate: output -->
```
status 200, 9577791 bytes
status 200, 803 bytes
```

The request for 200000 books returns 9,577,791 bytes, against 803 bytes for 20.
The weak build sends whatever count the client asks for, and the server must
build and send all of it for one request.

The weak build clamps `limit` at 300000, in the lab script
(`examples/security-lab/labs/18-07.sh`), so that a fuzz run cannot exhaust the
node. That clamp is a safety valve for the lab, not a control. A real service
must enforce its own limit on every list it returns, as the fixed build does
next.

Step 17 sends the same requests to the fixed build. It also sends a body of
100000 bytes to each build, to test the size of a request body. The body file
is made with `head` in the working directory. The fixed build's body cap is
4096 bytes, set in the lab script.

```bash
curl -s -w ' [%{http_code}]\n' -H "Authorization: Bearer $ALICE" "$FIXED/api/books?limit=200000"
curl -s -o /dev/null -w 'limit=100: status %{http_code}, %{size_download} bytes\n' -H "Authorization: Bearer $ALICE" "$FIXED/api/books?limit=100"
head -c 100000 /dev/zero | tr '\0' 'a' | sed 's/^/{"name":"/; s/$/"}/' >big-body.json
curl -s -o /dev/null -w 'body of 100000 bytes, weak: %{http_code}\n' -X PATCH -H "Authorization: Bearer $ALICE" --data-binary @big-body.json $WEAK/api/me
curl -s -w ' body of 100000 bytes, fixed [%{http_code}]\n' -X PATCH -H "Authorization: Bearer $ALICE" --data-binary @big-body.json $FIXED/api/me
```

<!-- gate: output -->
```
{"error":"limit must be an integer from 1 to 100"} [400]
limit=100: status 200, 4085 bytes
body of 100000 bytes, weak: 200
{"error":"body too large"} body of 100000 bytes, fixed [413]
```

The fixed build refuses `limit=200000` with a 400 and a message that states
the range. The valid request, `limit=100`, returns 200 with 4085 bytes. The
page size is validated on the server, so a client cannot ask for more than the
range allows.

The body test is deliberate on the weak side. The weak build reads the
100000-byte body and answers 200. The fixed build answers 413, body too large,
for the same body. A per-IP rate limit at the edge does not solve this. Step
16 is one request, and one request with a large `limit` passes a request-rate
limit without trouble. The rate limit counts how often a client asks. The page
size and the body size are limits on each request, and they need checks in the
API. The edge rate limit is covered in [13.07][edge], and it belongs next to
these checks, not in place of them.

The OWASP prevention text for API4 asks for server-side validation of the
parameter that controls the number of records returned, a maximum size for
incoming parameters and payloads, and rate limiting. The fixed build does the
first two inside the handler. The third is the edge's job.

Source: [OWASP API4:2023, Unrestricted Resource Consumption][owasp-api4]

### JWT flaws, forged then refused

This section is OWASP API2:2023, Broken Authentication, applied to the token.
The weak build believes what a token says about itself. Each forgery below is
built by hand with the lab's helper, so the signature, or its absence, is the
only thing that changes. Each token is sent to the weak build and to the fixed
build. The weak build answers 200 every time. The fixed build answers 401.
Steps 18 to 20 are deliberate: each one forges or ages a token to show the
weak build accepting it.

Step 18 is the simplest flaw. The header says `"alg":"none"` and the signature
part is empty. That is what an unsecured JWS looks like. RFC 7518 section 3.6
says an implementation must not accept an unsecured JWS by default, so a
verifier that does accept one departs from the spec.

```bash
NONE=$($PY none carol)
$PY decode "$NONE"
echo "weak:  $(req -H "Authorization: Bearer $NONE" $WEAK/api/admin/orders)"
echo "fixed: $(req -H "Authorization: Bearer $NONE" $FIXED/api/admin/orders)"
```

<!-- gate: output -->
```text
{"alg":"none","typ":"JWT"}
{"iss":"https://idp.lab.invalid/realms/bookstore","aud":"bookstore-api","sub":"carol","iat":1796935610,"exp":1796939210}
weak:  200
fixed: 401
```

The token names carol, the admin in this lab. The claims above are the decoded
payload. The token itself is not printed. The claims look right, so the payload
does not give the forgery away. The verifier has to refuse the header before it
trusts anything else.

Step 19 needs one more fact. The server holds an RSA public key, and that key
is meant to be public. An HS256 token is signed with a shared secret. If a
verifier takes the algorithm from the token and then uses the key it holds as
the HMAC secret, the public key becomes the secret. Anyone who has the public
key can then sign a token the verifier accepts. The
[2015 write-up on JWT library flaws][auth0-2015] describes this key confusion
and the none flaw as they appeared in libraries.

```bash
CONF=$($PY confusion carol keys/public.pem)
$PY decode "$CONF"
echo "weak:  $(req -H "Authorization: Bearer $CONF" $WEAK/api/admin/orders)"
echo "fixed: $(req -H "Authorization: Bearer $CONF" $FIXED/api/admin/orders)"
```

<!-- gate: output -->
```text
{"alg":"HS256","typ":"JWT"}
{"iss":"https://idp.lab.invalid/realms/bookstore","aud":"bookstore-api","sub":"carol","iat":1796935610,"exp":1796939210}
weak:  200
fixed: 401
```

Step 20 tests two claims instead of the header. Both tokens are signed with the
lab's RSA private key, so the signature is not what fails. The first token
expired 100 seconds ago. The second names another audience, `other-api`, and
not `bookstore-api`. The weak build accepts both. The fixed build refuses both.

```bash
OLD=$($PY rs256 alice keys/private.pem -100)
OTHER=$($PY rs256 alice keys/private.pem 3600 other-api)
echo "expired:        weak $(req -H "Authorization: Bearer $OLD" $WEAK/api/me), fixed $(req -H "Authorization: Bearer $OLD" $FIXED/api/me)"
echo "other audience: weak $(req -H "Authorization: Bearer $OTHER" $WEAK/api/me), fixed $(req -H "Authorization: Bearer $OTHER" $FIXED/api/me)"
```

<!-- gate: output -->
```text
expired:        weak 200, fixed 401
other audience: weak 200, fixed 401
```

### The verifier checklist

The fixed verifier checks the header first, then the signature, then the
claims. The algorithm comes from the service, not from the token, and it is
settled before any key is touched. Step 21 prints the function as written.

```bash
sed -n '/^function verifyFixed/,/^}/p' app/server.js
```

<!-- gate: output -->
```text
function verifyFixed(token) {
  const parts = token.split('.');
  if (parts.length !== 3) throw new Error('malformed');
  const [h, p, s] = parts;
  const header = JSON.parse(b64(h).toString());
  const want = AUTH === 'hs256' ? 'HS256' : 'RS256';
  if (header.alg !== want) throw new Error('algorithm not allowed');
  if (header.typ !== 'JWT') throw new Error('wrong typ');
  if (AUTH === 'rs256' && header.kid !== KID) throw new Error('unknown kid');
  const data = h + '.' + p;
  if (want === 'HS256') {
    const mac = crypto.createHmac('sha256', HS).update(data).digest();
    const got = b64(s);
    if (got.length !== mac.length || !crypto.timingSafeEqual(got, mac)) throw new Error('bad signature');
  } else if (!crypto.verify('RSA-SHA256', Buffer.from(data), PUB, b64(s))) {
    throw new Error('bad signature');
  }
  const c = JSON.parse(b64(p).toString());
  const now = Math.floor(Date.now() / 1000);
  if (c.iss !== ISS) throw new Error('wrong iss');
  const aud = Array.isArray(c.aud) ? c.aud : [c.aud];
  if (!aud.includes(AUD)) throw new Error('wrong aud');
  if (typeof c.exp !== 'number' || c.exp <= now) throw new Error('expired');
  if (typeof c.nbf === 'number' && c.nbf > now + 30) throw new Error('not yet valid');
  if (typeof c.sub !== 'string' || !users[c.sub]) throw new Error('unknown subject');
  return c;
}
```

Each check in the function maps to a row in the table. The section numbers are
the ones [RFC 8725][rfc-8725] uses. The `typ` row is not a match for section
3.11. That section asks for a distinct, application-specific `typ` value for
each kind of token, such as `secevent+jwt` or `application/example+jwt`, so
that one kind of JWT cannot be accepted as another. Requiring the generic
value `JWT` gives none of that protection, and this lab does not use an
application-specific type.

| RFC | Check | Where it shows |
|---|---|---|
| 8725 3.1, 3.2 | Algorithm pinned | `header.alg` must equal `want` |
| - | `typ` sanity check, weaker than 8725 3.11 | `header.typ` must be `JWT` |
| - | Key id | In `rs256` mode, must equal `KID` |
| - | Signature | `timingSafeEqual`, or `crypto.verify` |
| 8725 3.8 | Issuer | `c.iss` must equal `ISS` |
| 8725 3.9 | Audience | `aud` must include `AUD` |
| - | Expiry | Refused when `c.exp <= now` |
| - | Not before | Refused when `c.nbf > now + 30` |
| 8725 3.8 | Known subject | `c.sub` must be a known user |
| 7518 3.2 | HS256 key of 32 bytes | Startup guard, local run |
| 8725 | `jku`, `x5u` never fetched | Not run, cited |

The table reads as follows. The service, not the token, settles the algorithm:
`want` comes from the service's `AUTH` setting, and the algorithm is fixed
before any key is touched. The `kid` is checked only in `rs256` mode. An HMAC
is compared in constant time and an RSA signature goes through
`crypto.verify`. The expiry has no leeway, and `nbf` has 30 seconds. The
startup guard is not in `verifyFixed`: the lab script's fixed build refuses
to start on an HS256 secret under 32 bytes, and that was checked on a local
Node run only, not in the lab run above. The last row is cited from RFC 8725
and no attack was run against it.

The table lists what to keep, not what to add. For each row, read the call site
in your own library rather than trusting its defaults.

[Chapter 13.04][ch13-04] lists what the service mesh checks on the way in: the
signature, `iss`, `aud`, `exp` and `nbf`, with a 60 second clock skew. That
list ends at the token. This chapter adds the half that sits in the service's
own code: which algorithm and key it accepts, and whether the subject is a
user it knows. A service that verifies a token itself, as the lab's service
does, needs those rows whatever the mesh in front of it does.

### A guessable HMAC secret

Steps 22 and 23 are deliberate. Step 22 turns to the legacy build. It signs
its tokens with HS256 and a shared secret. An attacker who captures one token
can try guesses offline, without touching the service. The lab builds the
captured token with the legacy secret, because it knows that secret. The
cracking step does not use it. The guesses come from a wordlist, run as a loop
over the standard library. The tools hashcat and jwt_tool do the same kind of
job. This chapter cites them and does not run them.

```bash
LEG=$($PY hs256 alice "$LEGACY_SECRET")
$PY decode "$LEG"
$PY crack "$LEG" words.txt
```

<!-- gate: output -->
```text
{"alg":"HS256","typ":"JWT"}
{"iss":"https://idp.lab.invalid/realms/bookstore","aud":"bookstore-api","sub":"alice","iat":1796935610,"exp":1796939210}
secret found: bookstore
```

The secret is the word `bookstore`, a word that is easy to remember and easy to
guess. RFC 8725 section 3.5 says why that is a problem:

> In particular, human-memorizable passwords MUST NOT be directly used as the
> key to a keyed-MAC algorithm such as "HS256".

Step 23 uses the secret. The lab signs a token for carol, the admin, and sends
it to the legacy build.

```bash
FORGED=$($PY hs256 carol "$LEGACY_SECRET")
echo "forged token on the legacy build: $(req -H "Authorization: Bearer $FORGED" $LEGACY/api/admin/orders)"
```

<!-- gate: output -->
```text
forged token on the legacy build: 200
```

Step 24 rotates the secret. The lab sets `NEWSECRET` to 32 random bytes from
`openssl rand -hex 32`, written as 64 hex characters. The 32 bytes are 256
bits, the key size RFC 7518 section 3.2 asks for with HS256. The rotation
applies the new secret to a Kubernetes Secret and restarts the legacy
Deployment, then waits for the rollout to finish.

```bash
kubectl -n p18-07-api create secret generic legacy-hmac --from-literal=secret="$NEWSECRET" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n p18-07-api rollout restart deployment/api-legacy
kubectl -n p18-07-api rollout status deployment/api-legacy --timeout=180s
```

<!-- gate: output -->
```text
Warning: resource secrets/legacy-hmac is missing the kubectl.kubernetes.io/last-applied-configuration annotation which is required by kubectl apply. kubectl apply should only be used on resources created declaratively by either kubectl create --save-config or kubectl apply. The missing annotation will be patched automatically.
secret/legacy-hmac configured
deployment.apps/api-legacy restarted
Waiting for deployment "api-legacy" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "api-legacy" rollout to finish: 1 old replicas are pending termination...
deployment "api-legacy" successfully rolled out
```

The rollout ends the old pod's port-forward. The lab script starts a new one
for `svc/api-legacy` on port 18083 and waits for `/healthz` before it runs the
next block, so if you run the printed commands by hand, restart that
port-forward first or `$LEGACY` will give no answer instead of 401 and 200.

Then the lab tests the old forgery, a fresh token and the wordlist again.

```bash
echo "token signed with the old secret: $(req -H "Authorization: Bearer $FORGED" $LEGACY/api/me)"
FRESH=$($PY hs256 alice "$NEWSECRET")
echo "token signed with the new secret: $(req -H "Authorization: Bearer $FRESH" $LEGACY/api/me)"
$PY crack "$FRESH" words.txt
```

<!-- gate: output -->
```text
token signed with the old secret: 401
token signed with the new secret: 200
secret not in the wordlist
```

The forged token that worked in step 23 now gets 401. A fresh token signed
with the new secret gets 200. The wordlist finds nothing. A wordlist can only
find what is on it, and 32 random bytes are not a word anyone would type.

Rotation replaces the secret. It does not stop a team from picking a weak one
next time, so the startup guard in the table above is the check that matters:
the service should refuse to start with a short HS256 secret.

### Nuclei

Nuclei runs templates against a target. A template is a file. It holds an
`id`, an `info` block, and an `http` block that names the request and the
matchers that decide whether a response is a finding. The [Nuclei HTTP
template guide][nuclei-http] covers the full format. The lab keeps its
templates as files in a `tpl` directory. Step 25 prints the one that checks
for an admin function that a customer token can reach.

```bash
cat tpl/admin-function-open.yaml
```

<!-- gate: output -->
```yaml
id: bookstore-admin-function-open
info:
  name: Admin function reachable with an ordinary customer token
  author: lab
  severity: high
  tags: lab,bfla
http:
  - method: GET
    path:
      - "{{BaseURL}}/api/admin/orders"
    headers:
      Authorization: "Bearer {{token}}"
    matchers-condition: and
    matchers:
      - type: status
        status:
          - 200
      - type: word
        part: body
        words:
          - '"owner"'
```

The token is not in the file. The template reads `{{token}}`, and the run
supplies it with `-var`. The `and` condition means both matchers must hold:
the status is 200, and the body contains the word `"owner"`. A 200 alone is
not enough to match.

Step 26 is deliberate: it runs the three templates against the weak build
with alice's token. `$WEAK` is the port-forward to the weak build, set up in
step 7, and `$ALICE` is alice's token, set up in step 8. The lab pins Nuclei at
v3.11.1, with the release's SHA-256 checked before the binary runs.

```bash
./nuclei -u $WEAK -t tpl -var token=$ALICE -duc -ni -nc -rl 20 -silent 2>&1 | sort
```

<!-- gate: output -->
```text
[bookstore-admin-function-open] [http] [high] http://127.0.0.1:18081/api/admin/orders
[bookstore-definition-open] [http] [info] http://127.0.0.1:18081/openapi.json
[bookstore-unbounded-page-size] [http] [medium] http://127.0.0.1:18081/api/books?limit=100000
```

Three matches. The admin function opens to a customer token. The page size is
unbounded, so `limit=100000` is accepted. The OpenAPI definition is open to
anyone who asks for it.

Step 27 runs the same templates against the fixed build.

```bash
./nuclei -u $FIXED -t tpl -var token=$ALICE -duc -ni -nc -rl 20 -silent 2>&1 | sort
```

<!-- gate: output -->
```text
[bookstore-definition-open] [http] [info] http://127.0.0.1:18082/openapi.json
```

Only the open definition is left. The admin and page-size templates find
nothing, because the fixed build checks the caller's role and caps the page
size. The definition is still public. The template rates it `info`.

Nuclei is a good fit for known checks, and for checks you write yourself for
one target. The templates above are small and easy to read. The lab's
templates carry one token each. The admin template asks whether alice's token
reaches an admin path. It does not ask whether alice's token is refused for
bob's order, because it never sees bob. A Nuclei HTTP template can send
several requests with different `Authorization` values and compare the
responses with a `dsl` matcher, as the request condition section of the
[HTTP template guide][nuclei-http] describes, but you write that logic and the mapping from
each object to its owner yourself. Schemathesis infers ownership from the
creates and lists it sees, so the next section covers it.

### Schemathesis with two users

Schemathesis reads the OpenAPI document and generates requests from it. Its
`object_level_authorization` check, which reports failure code ST402, needs
two identities. It gets them from `schemathesis.toml`, which names a Web
Fuzzing Commons auth file with one entry per user. The [object-level
authorization guide][st-object-guide] and the [auth guide][st-auth-guide]
describe the setup. The lab runs Schemathesis 4.35.3. It reads the lab's
`openapi.json`, which lists only books and orders, so it generates no request
for `/api/me` or `/api/admin/orders`.

Step 28 shows the two-user configuration.

```bash
cat st/schemathesis.toml
jq '.auth[] | {name, header: .fixedHeaders[0].name}' st/auth.json
```

<!-- gate: output -->
```text
[auth.wfc]
path = "auth.json"
peers = ["alice", "bob"]
{
  "name": "alice",
  "header": "Authorization"
}
{
  "name": "bob",
  "header": "Authorization"
}
```

The `peers` list is what turns on the object-level check. With one user,
Schemathesis can fuzz the API, but it has nobody to compare against. With
alice and bob, it can ask whether bob receives what alice owns. Each
`fixedHeaders` entry names the header that carries that user's token.

Step 29 is deliberate: it fuzzes the weak build. The helper `st_run` is
defined in the lab script, and it runs the pinned Schemathesis image against
the URL it is given, with `--max-examples 50` and `--seed 1`.

```bash
st_run $WEAK st-weak.txt
sed -n '/^Failures:/,/^Seed:/p' st-weak.txt
```

<!-- gate: output -->
```text
exit=1
Failures:
  ❌ ST402 Object-level authorization bypass: 1
  ❌ ST101 Server error: 2
  ❌ ST201 Schema-violating request accepted: 2
  ❌ ST103 Undocumented status code: 2

For more information, run `st explain <code>` for ST101, ST103, ST201, ST402.

Test cases:
  572 generated, 5 found 7 unique failures

Seed: 1
```

The run exits 1, which Schemathesis uses for a failed check. It reports four
kinds of failure. ST402 is the object-level bypass. ST101 is a server error,
seen twice. ST201 is a request that the schema forbids, which the service
accepted, seen twice. ST103 is a status code the document does not list, also
seen twice. Across 572 generated cases, the run found seven unique failures.

Step 30 shows the object-level failure in full.

```bash
grep -m1 -A5 '^- ST402' st-weak.txt
```

<!-- gate: output -->
```text
- ST402 Object-level authorization bypass

    `bob` received the `Order` that `alice` owns

    Owner: GET /api/orders/2001 as alice -> 200
    Peer:  GET /api/orders/2001 as bob -> 200 (equivalent body)
```

This is the BOLA from earlier in this chapter, found by a tool instead of by
hand. The same order, fetched as its owner and as a peer, returns the same
body. Schemathesis reports it because the run had a peer to replay as.

Note what that means. The fuzz run reached the BOLA only because two users
were configured. The check needs a peer to replay each request as, and with
one token there is no peer.

Step 31 runs the same configuration against the fixed build.

```bash
st_run $FIXED st-fixed.txt
sed -n '/^Test Phases:/,/^Seed:/p' st-fixed.txt
```

<!-- gate: output -->
```text
exit=0
Test Phases:
  ⏭  Examples
  ✅ Coverage
  ✅ Fuzzing
  ✅ Stateful

Test cases:
  512 generated, 512 passed

Seed: 1
```

The fixed build exits 0, with 512 cases generated and 512 passed. The three
phases that ran, Coverage, Fuzzing and Stateful, are clean. The Examples phase
shows the skip marker, so it is not a pass. The OpenAPI document the lab wrote
has no `example` values. Schemathesis documents the phase names and the exit
codes in its [CLI reference][st-cli].

This run does not move the Scorecard score from [07.03][ch07-03]. The
[Scorecard Fuzzing check][scorecard-checks] looks for OSS-Fuzz membership,
ClusterFuzzLite, Go native fuzzing, and a short list of property-based testing
libraries for Haskell, JavaScript and TypeScript, Erlang, C# and F#. It does
not list Schemathesis or any other API fuzzer. Fuzzing the API from its OpenAPI
document closes the API-fuzzing gap in substance, because it found server
errors, schema violations and the object-level flaw on the weak build. The
score in 07.03, `Fuzzing 0: project is not fuzzed`, stays what it is. The lab
did not re-run Scorecard.

### ZAP: an authenticated active scan from a plan

ZAP's Automation Framework runs a plan from a file. A plan lists jobs in
order. The lab's plan imports the OpenAPI definition, runs a passive scan,
runs an active scan, and writes a report. The [automation framework
documentation][zap-af] lists the job types.

Know what the scan can reach before you read its result. The lab's
`openapi.json` declares three paths: `/api/books`, `/api/orders` and
`/api/orders/{id}`. It does not declare `/api/me`, where the mass-assignment
flaw is, or `/api/admin/orders`, where the BFLA flaw is, and the plan has no
spider job to find them. ZAP attacked only what the definition listed.
Schemathesis, later in this chapter, was fed the same file.

An active scan sends attack payloads, and ZAP says so. Its [active scan
page][zap-ascan] reads: "You should NOT use it on web applications that you do
not own." The lab follows that rule in code. Step 32 puts a guard in front of
every scan, and the guard refuses any target that is not a local port-forward
to the lab. The refusal of `http://app.example.com` is the deliberate part of
the step.

```bash
zap_guard $WEAK
zap_guard http://app.example.com
```

<!-- gate: output -->
```text
ok: http://127.0.0.1:18081 is a local port-forward to the lab
refused: http://app.example.com is not a local port-forward to the lab
```

The guard accepts the weak build's port-forward and refuses a public name. It
is a string check in the lab script, a lab convenience and not a control.

Step 33 prints the plan for the unauthenticated scan. The `sed` replaces the
work directory with a placeholder, so the path does not show.

```bash
sed "s#$work#<work>#" plan-unauthenticated.yaml
```

<!-- gate: output -->
```yaml
env:
  contexts:
    - name: api
      urls:
        - http://127.0.0.1:18081
      includePaths:
        - http://127.0.0.1:18081.*
  parameters:
    failOnError: false
    failOnWarning: false
    progressToStdout: true
jobs:
  - type: openapi
    parameters:
      apiUrl: http://127.0.0.1:18081/openapi.json
      targetUrl: http://127.0.0.1:18081
      context: api
  - type: passiveScan-wait
    parameters:
      maxDuration: 2
  - type: activeScan
    parameters:
      context: api
      maxRuleDurationInMins: 1
      maxScanDurationInMins: 4
      threadPerHost: 2
  - type: report
    parameters:
      template: traditional-json
      reportDir: <work>/zap-out
      reportFile: unauthenticated
```

The `openapi` job reads the definition and adds its paths to the context. The
`activeScan` job is the one that attacks, and its two time limits keep it
bounded. The `report` job writes JSON that the next step reads.

The authenticated plan is the same plan with one job added. Step 34 shows the
difference.

```bash
diff plan-unauthenticated.yaml plan-authenticated.yaml | sed "s/Bearer [A-Za-z0-9._-]*/Bearer <alice's token>/"
```

<!-- gate: output -->
```text
12a13,22
>   - type: replacer
>     parameters:
>       deleteAllRules: true
>     rules:
>       - description: bearer token for alice
>         url: http://127.0.0.1:18081.*
>         matchType: req_header
>         matchString: Authorization
>         matchRegex: false
>         replacementString: "Bearer <alice's token>"
31c41
<       reportFile: unauthenticated
---
>       reportFile: authenticated
```

The added job is a `replacer`. It adds an `Authorization` header to every
request that matches the URL. ZAP's [authentication
helper][zap-authhelper-plan] uses the same `req_header` match for header-based
authentication. The report name changes too, so the two runs write separate
files.

Step 35 is deliberate: an active scan of the weak build, with no token. The
status codes below are what the service answered to a stranger. They are
counted from the weak pod's own request log, not from ZAP's report, by the
`zap_run` helper in the lab script.

```bash
zap_run unauthenticated
zap_alerts unauthenticated
```

<!-- gate: output -->
```text
zap exit=0
28 x 200
926 x 401
9 x 405
alerts: 0
```

Most requests got a 401, which is the right answer. The service answers
`/healthz` and `/openapi.json` without a token, and that is where the 28
responses with a 200 come from. ZAP raised no alerts. These counts move by a
few requests between runs of the lab, and by more than a dozen for the 401s,
so this chapter quotes the recorded run only.

Step 36 is deliberate: the same active scan, with alice's token on every
request. The counts come from the pod's request log as before, and the alerts
come from ZAP's report.

```bash
zap_run authenticated
zap_alerts authenticated
```

<!-- gate: output -->
```text
zap exit=0
89 x 200
219 x 201
9 x 400
452 x 404
9 x 405
215 x 500
Informational (Medium) | User Agent Fuzzer | 3
Low (Low) | Cross Site Scripting Weakness (Persistent in JSON Response) | 1
alerts: 2
```

With a valid token, the service answers 89 requests with a 200 and 219 with a
201. It also answers 215 with a 500. A 201 means the scan created records, and
a 500 means the scan made the handler fail. ZAP raised two alerts: an
informational note about the User Agent Fuzzer, and a low-risk cross-site
scripting weakness in a JSON response. The 500s are in the counts and not in
the alerts.

Step 37 asks whether either report names an authorization flaw. The lab checks
the alert names for authorization-related words.

```bash
jq -r '.site[]?.alerts[]? | .name' zap-out/authenticated.json | grep -i -c -E 'authoriz|access control|IDOR|privilege|mass assign'
```

<!-- gate: output -->
```text
0
```

The count is 0. That is the honest result, and it is not a pass. BOLA, BFLA
and mass assignment were all live on the weak build, as the earlier steps
showed. ZAP did not name any of them, and the two alerts it did raise are
generic. For BFLA and mass assignment that is no measure of ZAP, because the
lab's definition does not list `/api/admin/orders` or `/api/me`, so ZAP never
sent a request to them. The object-level flaw is the fair comparison: both
tools had `/api/orders/{id}`, the two-user Schemathesis run reached it, and
this scan did not.

Compare this with the ZAP baseline in [07.03 step 11][ch07-03-zap], which runs
the baseline on a throwaway kind cluster. This chapter's scan is active. Run it
only on a disposable deploy that you own, as the lab does. The lab's plan,
guard and helpers are in [the lab script][lab-script], and the captured run is
in [its evidence file][lab-evidence].

Step 38 deletes the namespace, and with it the three builds and everything the
scan wrote.

```bash
kubectl delete ns p18-07-api --ignore-not-found --wait=false
```

<!-- gate: output -->
```text
namespace "p18-07-api" deleted
```

### IAST in one paragraph

Interactive application security testing, or IAST, takes a different route
from the scanners above. It places sensor modules inside the application's
code, and the sensors watch what the code does while the tests run. The [OWASP
DevSecOps Guideline][owasp-iast] describes it as a method that tests the
application while the app is run. This chapter does not install an IAST agent
and the lab does not run one. It is a concept here, and it is listed under
Cited, not run.

### Where a WAF stops helping

[13.07][edge] puts a WAF and a per-tenant rate limit at the edge. The WAF
loads the OWASP Core Rule Set, whose rule groups that chapter lists are SQL
injection, XSS, command injection, path traversal, file upload and HTTP
protocol violations. Those rules look for a hostile payload in a request. The
requests in steps 9 to 23 carry none. Alice asking for order 1002 is a
well-formed `GET`. Her `PATCH` is well-formed JSON. The forged tokens are
well-formed strings in an `Authorization` header. No rule can tell that alice
may not read order 1002, for the reason the mesh cannot: the edge does not
hold the order's owner. A per-tenant rate limit counts requests, and step 16
needed one request. The edge is a layer worth having, and the checks in the
handler are the ones that answer these attacks. This chapter did not put the
lab service behind the edge, so the paragraph is reasoning from the 13.07
rule list and OWASP API4, which asks for a parameter check as well as rate
limiting, and not a measurement. It is listed under Cited, not run.

## Cited, not run

Each item below is named in this chapter and was not run in the lab. Each has
its upstream source.

- **The official nuclei-templates library, v10.5.4.** The release attaches
  only a checksums file, so the lab used its own three templates. Sources:
  [nuclei-templates v10.5.4][nuclei-templates] and the [HTTP template
  guide][nuclei-http].
- **hashcat and jwt_tool for cracking a JWT HMAC secret.** The lab used a
  wordlist loop from the Python standard library. hashcat has a JWT mode,
  number 16500, and [jwt_tool][jwt-tool] lists a dictionary attack on weak
  keys. Sources: [RFC 8725 section 3.5][rfc-8725] and the
  [hashcat example hashes][hashcat-hashes].
- **`jku` and `x5u` header trust.** A verifier that fetches its own key from a
  URL the token names is the flaw. The fixed verifier reads neither header, but
  no attack was run. Source: [RFC 8725][rfc-8725].
- **ZAP form, JSON, script and browser-based authentication, and the
  authhelper add-on.** Only header authentication through a `replacer` job was
  run. Sources: the [Automation Framework][zap-af] documentation and the
  [authhelper header plan][zap-authhelper-plan].
- **The ZAP full scan script `zap-full-scan.py`.** It ships in the ZAP Docker
  images and runs a spider, the passive scan and an active scan against a
  target URL. The lab used Automation Framework plans instead. Source:
  [ZAP full scan][zap-full-scan].
- **An `exitStatus` job in the ZAP plan.** The lab's plans have none, so the
  exit code never reflected alerts. A CI stage that must fail on alerts would
  add one. Source: the [Automation Framework][zap-af] documentation.
- **The ZAP API scan script `zap-api-scan.py`.** It ships in the ZAP Docker
  images, imports a definition and runs an active scan tuned for APIs. The lab
  used Automation Framework plans instead. Source: [ZAP API scan][zap-api-scan].
- **Schemathesis stateful link testing and `loginEndpointAuth`.** The lab sent
  fixed bearer headers, and its OpenAPI document declares no links. The run
  set no `--phases` option, so the Stateful line in step 31 is a default phase
  and not a test of links the lab wrote. Sources:
  the [Schemathesis auth guide][st-auth-guide] and the [CLI reference][st-cli].
- **Wiring Schemathesis, Nuclei or a ZAP active scan into the 07.03 pipeline.**
  The lab ran them from the lab script on the runner. Nothing was added to
  the reusable workflow or to `ci/scan.sh`, so this chapter does not claim CI
  integration. Source: the [Schemathesis CLI reference][st-cli] for the exit
  codes a pipeline stage would read.
- **A change in the Scorecard Fuzzing score.** Scorecard was not re-run. Source:
  the [Scorecard checks][scorecard-checks].
- **IAST.** No agent was installed. Source: the [OWASP DevSecOps
  Guideline][owasp-iast].
- **A WAF in front of the API.** The lab service has no edge in front of it.
  Sources: [13.07][edge] and [OWASP API4][owasp-api4].
- **The startup guard for a short HS256 secret.** The lab script's fixed build
  refuses to start on an HS256 secret under 32 bytes. That was checked on a
  local Node run only, not on the cluster. Source: [RFC 7518 section
  3.2][rfc-7518].

## How it works under the hood

Schemathesis reads the service's OpenAPI description, generates requests from
it and checks each response against a set of rules. ZAP runs a plan, a file
that lists jobs in order, and drives an active scan against the running
service. Neither tool can tell whether a user should see a record unless it is
told who the users are. How the tokens are issued and verified is covered in
[05.01][ch05-01] and [13.04][ch13-04]. This section covers only how the two
scanners use them.

**Schemathesis ties objects to owners.** The check is
`object_level_authorization`, and its failure code is ST402. It needs an
`[auth.wfc]` section in `schemathesis.toml` with at least two `peers`, and a
Web Fuzzing Commons auth document with `fixedHeaders`. The
[object-level guide][st-object-guide] and the [auth guide][st-auth-guide] set
out the details. The check does three things:

1. It ties an object to a user. An object is the user's own when the user
   created it, or when a list the user asked for returned it and another peer's
   list did not.
2. It replays the owner's `GET` as each other peer. It never repeats writes.
3. It reports a failure when a peer gets a 2xx response with the same object,
   the same id and matching values in the fields both bodies share.

Objects whose values come back masked, objects that are public, and resources
shared by design are passed or can be excluded, and with no `peers` the check
does not run at all. That is why step 29 found the BOLA on order 2001: the run
created that order as one user, held a second user to replay it as, and got the
same body back. The order was one the fuzz run created itself, not one of the
seeded orders.

The exit codes are 0 when every check passes, 1 when a check failed and 2 when
the tool could not do its job, per the [CLI reference][st-cli]. Steps 29 and 31
showed 1 and 0. Exit 2 is the code to watch in a pipeline: a run that did not
happen must not read as a pass.

**ZAP runs a plan, and the plan is the record.** The Automation Framework
reads a plan file and runs its jobs in order, as the
[Automation Framework page][zap-af] lists them. A run started with `-cmd
-autorun plan.yaml` exits 0 when it is ok, 1 on errors and 2 on warnings, and
an `exitStatus` job can override those codes. The lab's unauthenticated plan
(step 33) has four jobs: `openapi`, `passiveScan-wait`, `activeScan` and
`report`. The `openapi` job loads the paths into the context, so the active
scan has requests to attack. The authenticated plan (step 34) adds a `replacer`
job first. A replacer rule with `matchType: req_header` sets a header on every
matching request, so a header replacer stands in for a login: every request
carries alice's token and the service sees alice. The plan sets `failOnError`
and `failOnWarning` to false, and those two parameters concern errors and
warnings in the plan itself, not alerts. The run exited 0 with two alerts
because the plan has no `exitStatus` job, and that job is what sets the exit
code from scan results. Without it, alerts never change the exit code. A zero
exit means the plan ran with no plan errors or warnings, and it is not a clean
bill of health. A reader who wants a CI stage to fail on alerts adds an
`exitStatus` job, which the lab did not run.

Keeping the plan in a file means the scan is the same every time, and a
reviewer can read what it does without running it.

**A scanner sees only the answers it can compare, and only the routes it is
given.** The 89 responses with status 200 under alice's token are each a
candidate for a finding, and ZAP has nothing to hold them against: there is no
second identity to ask for the same record. A 200 for `/api/orders/1002` and a 200 for `/api/orders/1001` look the
same to a tool that does not know who owns which. Schemathesis has the second
identity through its peers, and that is why it reported ST402 where ZAP
reported nothing. Object-level authorization therefore needs a second identity in the
test. That reasoning covers BOLA only. For BFLA and mass assignment the lab's
definition never listed `/api/admin/orders` or `/api/me`, so neither ZAP nor
Schemathesis sent a request there, and their silence says nothing about what
the tools can do. Nuclei reached the BFLA only because a template named the
admin path and the status to expect. The lab did not add those routes to the
definition and re-run, so whether a spec-driven scan would have found them is
unmeasured.

## Production notes

> **In production:** Scan a disposable deploy, never production. The active
> scan in step 36 drew 219 responses with status 201 and 215 with status 500
> from the weak build. Point a scanner at a deploy that you can delete, and
> keep that deploy off any path that real users reach.

> **In production:** Seed it and throw it away. An active scan writes. If its
> writes stay in place, the next run works from data that the last scan
> changed, and its results stop meaning what they say. Rebuild the data from a
> seed before each run.

> **In production:** Rate limits and a WAF interfere with an active scan. A
> scan sends many requests in a short time, and an edge rate limit or WAF
> rule answers some of them with codes the scan did not expect. The results
> then describe the edge, not the service behind it. The lab's plan keeps
> `threadPerHost` at 2 and caps each rule at one minute, which is a start, not
> a guarantee. The edge controls are covered in [13.07][edge].

> **In production:** Use short-lived per-user scan tokens. The lab used a
> token for the lab user alice. In production, mint a token for a scan account
> for the length of one run, scope it to the one identity the scan needs, and
> let it expire. Give Schemathesis a second scan account as its peer. How
> tokens are issued and checked is in [05.01][ch05-01] and [13.04][ch13-04].

> **In production:** Keep BOLA tests in the service's own test suite. The
> scanner finds some object-level failures, and only when it has two identities
> and a contract to work from. A test in the service's own suite runs on every
> build, names the exact object and owner it checks, and fails in the same
> build that broke it. OWASP's [API1 entry][owasp-api1] calls for tests of the
> authorization mechanism for this reason. The scanner is a second check on
> that suite, not a replacement for it.

> **In production:** Place each tool in the pipeline on purpose, and know that
> this chapter did not do it. Schemathesis can run as a gate after a deploy
> to a disposable environment, before promotion. The ZAP plan writes data and
> caps its active scan at four minutes, so it belongs in a scheduled job
> against the same disposable deploy, not on every commit. The pipeline
> stages are in [07.03][ch07-03]. Nothing here was wired into
> [`ci/scan.sh`][ci-scan], and the lab ran the scanners from its own script,
> so this chapter shows no CI run.

> **In production:** The lab's target guard is not a control. The `zap_guard`
> helper refused `http://app.example.com` and accepted only the local
> port-forward, as step 32 shows. It checks a string on the operator's
> machine. It does not stop a scan of a real host started from a machine that
> can reach one. Production needs its own control, such as an allow-list in
> the scanner's configuration and a deploy that cannot reach real data.

> **In production:** Run only against clusters and repositories you own. The
> ZAP documentation states this directly: "You should NOT use it on web
> applications that you do not own." The [active scan page][zap-ascan] has the
> wording. The active scan template says the same in its own words: it
> "actively attacks the target so should only be used with permission".

## Quick Reference

These are the secure forms the lab's fixed build uses. The weak forms stay in
the lab. The only manifests in this chapter are the lab's own, and each carries
the baseline from [01.01](../01-core-workloads/01-pods.md#baseline). This
section shows the code and configuration the lab checked.

- **Owner check.** Load the record, then compare its owner with the subject
  of the verified token. On a mismatch, answer 404 with the same body a
  missing record gets. Do not answer 403 here, because 403 tells the caller
  that the record exists.

- **Role check.** Read the caller's role from the server's own record, looked
  up by the token's subject. The lab's tokens carry no role claim, so there
  is nothing in the token to trust for an admin decision. Every admin route
  needs the check, the delete as well as the list.

- **Field allow-list.** Write only the fields the client may change, here
  `name` and `nickname`. Refuse any other field with a 400 that names it.

- **Page-size cap and body cap.** Validate `limit` as an integer from 1 to
  100, and answer 400 otherwise. Refuse a body over 4096 bytes with 413. The
  lab sends a 100000 byte body to the fixed build and gets 413. A per-IP rate
  limit at the edge is an addition, not a replacement.

- **HS256 secret.** At least 32 bytes from a random source, never a word.
  Refuse to start on a shorter one. The guard in the lab script was checked on
  a local run only.

- **Verifier checklist.** Run these checks in this order, and reject the
  token at the first failure:

  1. The token has three dot-separated parts.
  2. The header `alg` equals the algorithm the verifier is configured for,
     not the one the token names.
  3. The header `typ` is `JWT`. This is a sanity check, weaker than the
     distinct per-token-type `typ` that RFC 8725 section 3.11 recommends.
  4. In RS256 mode, `kid` is a key id the verifier knows.
  5. The signature checks with that algorithm and key. An HMAC is compared
     in constant time.
  6. `iss` is the expected issuer.
  7. `aud` includes this API's audience.
  8. `exp` is in the future.
  9. `nbf`, if present, is no more than 30 seconds ahead.
  10. `sub` is a known user.

- **Schemathesis peers.** An object-level check needs two identities to
  compare. Declare them in `schemathesis.toml`, with one entry per user in
  the auth file:

```toml
[auth.wfc]
path = "auth.json"
peers = ["alice", "bob"]
```

- **ZAP plan skeleton.** The unauthenticated plan has four jobs: `openapi`,
  `passiveScan-wait`, `activeScan` and `report`. Its context scopes them to
  the lab port-forward. Its parameters concern plan errors and warnings, not
  alerts, and the plan has no `exitStatus` job:

```yaml
env:
  contexts:
    - name: api
      urls:
        - http://127.0.0.1:18081
      includePaths:
        - http://127.0.0.1:18081.*
  parameters:
    failOnError: false
    failOnWarning: false
    progressToStdout: true
jobs:
  - type: openapi
    parameters:
      apiUrl: http://127.0.0.1:18081/openapi.json
      targetUrl: http://127.0.0.1:18081
      context: api
  - type: passiveScan-wait
    parameters:
      maxDuration: 2
  - type: activeScan
    parameters:
      context: api
      maxRuleDurationInMins: 1
      maxScanDurationInMins: 4
      threadPerHost: 2
  - type: report
    parameters:
      template: traditional-json
      reportDir: <work>/zap-out
      reportFile: unauthenticated
```

  The authenticated plan adds a `replacer` job as the first entry under
  `jobs:`. It sets the Authorization header on every request to the API:

```yaml
  - type: replacer
    parameters:
      deleteAllRules: true
    rules:
      - description: bearer token for alice
        url: http://127.0.0.1:18081.*
        matchType: req_header
        matchString: Authorization
        matchRegex: false
        replacementString: "Bearer <alice's token>"
```

- **Nuclei template skeleton.** This template has an `id`, an `info` block,
  and one `http` request. Both matchers must hold, because
  `matchers-condition` is `and`:

```yaml
id: bookstore-admin-function-open
info:
  name: Admin function reachable with an ordinary customer token
  author: lab
  severity: high
  tags: lab,bfla
http:
  - method: GET
    path:
      - "{{BaseURL}}/api/admin/orders"
    headers:
      Authorization: "Bearer {{token}}"
    matchers-condition: and
    matchers:
      - type: status
        status:
          - 200
      - type: word
        part: body
        words:
          - '"owner"'
```

- **Exit codes.** ZAP automation plans exit 0 when they are ok, 1 on errors,
  and 2 on warnings. An `exitStatus` job can override these. Schemathesis
  exits 0 when every check passes, 1 when a check fails, and 2 when it could
  not do its job. The lab's Schemathesis run against the weak build exited 1,
  and the fixed build's run exited 0. The sources are the
  [Automation Framework][zap-af] documentation and the
  [Schemathesis CLI reference][st-cli].

## Test your understanding

Open each drawer to check your answer. Each answer points back to a step in
the lab.

<details markdown="1">
<summary>Why can the mesh policy in 13.04 not stop BOLA?</summary>

The mesh policy in [13.04][ch13-04] decides which identity may call which
service and path. The call that BOLA makes is allowed by that policy. It comes
from a signed-in user with a valid token, to an endpoint that user may call.
The question BOLA turns on is whether this user may read this one order. Only
the service knows who owns the order, so the owner check has to run in the
handler, next to the record. Step 11 shows that check, and step 10 shows it
refusing alice.

</details>

<details markdown="1">
<summary>Why 404, not 403, for another user's order?</summary>

In step 10 the fixed build answers alice's request for order 1002 with
`{"error":"not found"} [404]`. That body is the same one a record that does
not exist gets, so a caller cannot tell the two apart. A 403 would confirm that
order 1002 exists and belongs to someone else, which is useful to an attacker
walking through order ids. Random ids make that walk harder, and OWASP prefers
them, but they are not the fix: an id that leaks still reaches the record on a
build with no owner check.

</details>

<details markdown="1">
<summary>What did the authenticated ZAP scan report and miss?</summary>

Step 36 ran with alice's token. The service answered 89 requests with 200,
219 with 201 and 215 with 500, and ZAP raised two alerts: a User Agent Fuzzer
note and a low-risk cross-site scripting weakness. Step 37 searched the alert
names for authorization terms and found 0. BOLA, BFLA and mass assignment were
all live on the weak build, and the scan named none of them. For BOLA, it checks
each response on its own and has no second identity to compare against, so it
cannot see that bob's order came back to alice. For BFLA and mass assignment,
the lab's definition did not list `/api/admin/orders` or `/api/me`, so ZAP
never requested them and the miss is a coverage limit of the lab, not a
finding about ZAP. The 500s appear in the counts
and not as an alert. The run exited 0 because the plan had no plan errors or
warnings and no `exitStatus` job, not because of `failOnError` and
`failOnWarning`, which concern the plan and not alerts. A zero exit code is not
a clean bill of health.

</details>

<details markdown="1">
<summary>What does Schemathesis need before it can report ST402?</summary>

The object-level check needs two things. The first is an `[auth.wfc]` block
in `schemathesis.toml` that names at least two `peers`. The second is an auth
document, here `auth.json`, that gives each peer a header through
`fixedHeaders`. Step 28 shows both. With them, step 29 reports ST402 on the
weak build: `bob` received the `Order` that `alice` owns. With one user the
run has nobody to replay the request as, and the BOLA stays hidden.

</details>

<details markdown="1">
<summary>Why did the weak verifier accept a public-key token?</summary>

Step 19 built an HS256 token and signed it with the bytes of the RSA public
key as the HMAC secret. The public key is public, so anyone can sign with it.
The weak build trusts the algorithm named in the token's header, then verifies
with the key it holds, and it answered 200 on the admin list. That is the key
confusion flaw. The fixed verifier takes the algorithm from its own
configuration and refuses a token whose `alg` differs, with
`if (header.alg !== want) throw new Error('algorithm not allowed')`, so the
same token gets 401. [RFC 8725][rfc-8725] section 3.1 says libraries must let
the caller name the set of algorithms they accept and must not use any other.

</details>

<details markdown="1">
<summary>Why does the secret "bookstore" fail the two RFCs?</summary>

[RFC 8725][rfc-8725] section 3.5 says human-memorizable passwords must not be
used directly as the key to a keyed MAC such as HS256. The legacy build's
secret is the word `bookstore`, and step 22 found it in a wordlist from one
captured token, with no request to the service. [RFC 7518][rfc-7518] section
3.2 says a key for HS256 must be at least as large as the hash output, 256
bits. Nine characters are 72 bits at most, and a word carries far less. Step 23
forged a token for carol with it and got 200. Step 24 rotated to 32 random
bytes: the forged token got 401, a fresh token got 200 and the wordlist found
nothing.

</details>

<details markdown="1">
<summary>Which tool would you pick for which job?</summary>

Nuclei fits a known check, or one you write for a single target, such as "does
a customer token reach this admin path". The lab's templates carry one token each. A template can carry two and
compare the responses, but you write that logic and the object-to-owner
mapping yourself. Schemathesis fits generated requests from the OpenAPI document, and it is the
tool of the three that reached the object-level flaw, because it was given two
users. ZAP fits a broad active scan of a disposable deploy for the generic
findings, such as the cross-site scripting weakness in step 36. It named no
authorization flaw, and for BFLA and mass assignment the lab's definition did
not list the routes, so that result is not a measure of ZAP. None of the three replaces the owner check, the
role check and the field allow-list in the handler.

</details>

## Further reading

- [OWASP API1:2023, Broken Object Level Authorization][owasp-api1]: the
  owner check, the ID choice, and the tests for it.
- [OWASP API3:2023, Broken Object Property Level Authorization][owasp-api3]:
  the field allow-list. The entry was named Mass Assignment before 2023.
- [OWASP API4:2023, Unrestricted Resource Consumption][owasp-api4]: the
  page-size cap, the body cap and rate limiting.
- [OWASP API5:2023, Broken Function Level Authorization][owasp-api5]: deny
  by default, and checks on administrative functions.
- [OWASP API Security Top 10 2023, the full list][owasp-api-top10]: the other
  five entries this chapter does not cover.
- [RFC 8725, JSON Web Token Best Current Practices][rfc-8725]: section 3.1 on
  algorithm lists, 3.5 on passwords as HMAC keys, 3.8 and 3.9 on the claims a
  verifier checks, and 3.11 on explicit, application-specific typing, which
  the lab does not apply.
- [RFC 7518, JSON Web Algorithms][rfc-7518]: section 3.2 on the key size for
  HS256, and section 3.6 on unsecured JWS.
- [Critical vulnerabilities in JSON Web Token libraries][auth0-2015]: the 2015
  write-up of the none and key confusion flaws.
- [ZAP Automation Framework][zap-af]: the job types, the exit codes and the
  `exitStatus` job.
- [ZAP active scan][zap-ascan]: what an active scan sends, and why it must only
  run against systems you own.
- [Nuclei running][nuclei-running]: the flags the lab used, such as `-duc`,
  `-silent` and `-rl`.
- [Nuclei HTTP templates][nuclei-http]: the template fields and matchers the
  skeleton uses.
- [Schemathesis CLI reference][st-cli]: the options and the exit codes.
- [Schemathesis checks][st-checks]: the built-in checks, including
  `object_level_authorization`.
- [Schemathesis object-level authorization guide][st-object-guide]: the peers
  setup behind ST402.
- [OpenSSF Scorecard checks][scorecard-checks]: what the Fuzzing check looks
  for, which does not include API fuzzers.
- [OWASP DevSecOps Guideline, IAST][owasp-iast]: how interactive testing
  watches the application from inside while tests run.

[ch05-01]: ../05-security/01-authn-authz-rbac.md
[ch07-03]: ../07-delivery/03-cicd-pipeline.md
[ch07-03-zap]: ../07-delivery/03-cicd-pipeline.md#11-dast-the-zap-baseline-on-a-throwaway-cluster
[ch13-04]: ../13-grand-capstone-bookstore-platform/04-real-auth-keycloak-irsa-istio-jwt.md
[edge]: ../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md
[ci-scan]: ../examples/bookstore/ci/scan.sh
[lab-run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48643548422
[nuclei-release]: https://github.com/projectdiscovery/nuclei/releases/tag/v3.11.1
[lab-script]: ../examples/security-lab/labs/18-07.sh
[lab-evidence]: ../examples/security-lab/evidence/18-07.txt
[owasp-api-top10]: https://api-security.owasp.org/editions/2023/en/0x11-t10
[owasp-api1]: https://api-security.owasp.org/editions/2023/en/0xa1-broken-object-level-authorization
[owasp-api3]: https://api-security.owasp.org/editions/2023/en/0xa3-broken-object-property-level-authorization
[owasp-api4]: https://api-security.owasp.org/editions/2023/en/0xa4-unrestricted-resource-consumption
[owasp-api5]: https://api-security.owasp.org/editions/2023/en/0xa5-broken-function-level-authorization
[rfc-8725]: https://www.rfc-editor.org/rfc/rfc8725.html
[rfc-7518]: https://www.rfc-editor.org/rfc/rfc7518.html
[auth0-2015]: https://auth0.com/blog/critical-vulnerabilities-in-json-web-token-libraries/
[jwt-tool]: https://github.com/ticarpi/jwt_tool
[hashcat-hashes]: https://hashcat.net/wiki/doku.php?id=example_hashes
[zap-af]: https://www.zaproxy.org/docs/automate/automation-framework/
[zap-ascan]: https://www.zaproxy.org/docs/desktop/start/features/ascan/
[zap-authhelper-plan]: https://github.com/zaproxy/zap-extensions/blob/main/addOns/authhelper/authhelperTest/src/main/zapHomeFiles/integration-tests/authhelper/plans/header-report-pass.yaml
[zap-api-scan]: https://www.zaproxy.org/docs/docker/api-scan/
[zap-full-scan]: https://www.zaproxy.org/docs/docker/full-scan/
[nuclei-running]: https://docs.projectdiscovery.io/opensource/nuclei/running
[nuclei-http]: https://docs.projectdiscovery.io/templates/protocols/http/basic-http
[nuclei-templates]: https://github.com/projectdiscovery/nuclei-templates/releases/tag/v10.5.4
[st-cli]: https://schemathesis.readthedocs.io/en/stable/reference/cli/
[st-checks]: https://schemathesis.readthedocs.io/en/stable/reference/checks/
[st-object-guide]: https://github.com/schemathesis/schemathesis/blob/v4.35.3/docs/guides/object-level-authorization.md
[st-auth-guide]: https://github.com/schemathesis/schemathesis/blob/v4.35.3/docs/guides/auth.md
[scorecard-checks]: https://github.com/ossf/scorecard/blob/main/docs/checks.md
[owasp-iast]: https://owasp.github.io/www-project-devsecops-guideline/latest/02c-Interactive-Application-Security-Testing
