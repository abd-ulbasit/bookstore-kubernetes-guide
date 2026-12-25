# Application security for platform engineers

> Platform teams own the paths that carry untrusted input into dangerous
> calls. This chapter reproduces the bug classes on those paths in a small Go
> service, fixes each with the primitive that removes it, follows SSRF from a
> fetch parameter to the kube-apiserver and closes it in code and in the
> network, and runs a Semgrep gate that blocks only new findings and a
> suppression that ends on a date.

**Estimated time:** ~40 min read · ~25 min hands-on (the lab is scripted; the
script itself ran in about 2 minutes on a 4 vCPU runner)

**Prerequisites:** [Part 07 ch.03](../07-delivery/03-cicd-pipeline.md): the
pipeline that runs Semgrep, gosec, CodeQL and ZAP ·
[Part 02 ch.06](../02-networking/06-network-policies.md): default-deny egress
· [Part 05 ch.02](../05-security/02-pod-security.md): the baseline and the
`restricted` level ·
[Part 05 ch.09](../05-security/09-running-security-on-a-platform-team.md):
the review every new service passes

**You'll know after this:**

- name the bug class behind a scanner finding, with its OWASP:2025 category
  and its CWE number
- reproduce SQL injection, reflected XSS, path traversal and command
  injection, then fix each with the primitive that removes the class
- say why Go's `encoding/xml` refuses an external entity, and what to check in
  a parser that does not
- trace SSRF from a request parameter to the kube-apiserver, and close it with
  a host allow-list, a resolved-address check and a NetworkPolicy
- write a Semgrep taint rule with a sanitizer, and test it with
  `semgrep --test`
- run a gate that fails only on findings a pull request adds, and enforce a
  reason and a date on every suppression
- read a SARIF file, and say what `upload-sarif` needs

<!-- tags: security, appsec, owasp, cwe, sast, semgrep, taint-analysis, ssrf, sarif, bandit, devsecops -->

## Why this exists

[Part 07 ch.03](../07-delivery/03-cicd-pipeline.md) runs Semgrep, gosec, CodeQL
and ZAP against a [fixture][fixture] that plants a few flaws. It shows the
tools reporting findings. It does not teach the bug classes those tools name,
the CWE vocabulary they use, the policy that decides whether a finding blocks a
merge, or how a suppression ends. A reader who finishes that chapter can run
the scanners and still not know what to do with the output.

A platform engineer is on both sides of this. You review other teams' code,
and you own the pipeline that scans it. So the job is to read a finding, say
what is wrong and which fix removes it, and decide whether it stops a merge.

Two earlier chapters close one specific path.
[Part 02 ch.06](../02-networking/06-network-policies.md) and
[Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md)
block egress to 169.254.169.254, the instance metadata address. Neither one
names the bug that makes that egress dangerous. That bug is server-side request
forgery (SSRF): a service that fetches a URL on behalf of a caller can be made
to fetch a URL the caller chose, including one inside the cluster or the cloud
account.

This chapter names each bug class, maps it to its OWASP and CWE entries, shows
the fix for it, and sets the policy for the gate that runs on every pull
request. The same policy decides which findings block and which ones wait.

Three other chapters of Part 18 are related:
[18.01](01-threat-modelling-as-a-method.md) on threat modelling,
[18.05](05-dependency-attacks-and-update-automation.md) on dependency attacks, and
[18.07](07-api-security-and-dast.md) on API security.

## Mental model

Almost every injection-class bug has the same four parts:

- **An untrusted source.** A request field, a header, an uploaded file, or a
  message from a queue that another party controls.
- **A dangerous sink.** A call that runs SQL, starts a shell, opens a file
  path, sends an outbound request, or parses a document with external
  references.
- **A primitive between them.** The string concatenation, the missing check,
  or the unvalidated parse that lets the source's bytes change what the sink
  does.
- **A fix at one of those three points.** Stop the data at the edge, change the
  sink so it takes values and not instructions, or remove the primitive.

A scanner finds the pairs. Semgrep and CodeQL follow a value from the source
to the sink. gosec flags dangerous sinks directly, and its G7xx rules are the
taint rules that follow a value across the code. Semgrep Community Edition
analyzes a flow only inside one function. A flow that crosses functions needs
the Pro engine, and the rule must set `interfile: true` under its `options`,
or the cross-function finding is missed ([Semgrep Pro engine][semgrep-pro]).
Knowing which of those a tool can see is part of reading its output.

A gate decides what blocks. The scanner only reports. The policy chooses
between every finding, only the new ones, or only the ones above a severity.
This chapter makes that choice on purpose and writes it down, so a reviewer
can read the policy the way they read the code.

The loop has four parts a platform team keeps true: find the pairs, fix the
primitive, decide what blocks, and record every exception with an end date.
The sections that follow take each part in turn.

## Threats and controls

The table lists the bug classes this chapter covers. Each row gives the
OWASP:2025 category and the CWE number, the fix the reader builds, the scanner
rule that reports it, and where to read more. A row that this chapter does not
teach says so and links out.

| Threat | OWASP:2025 and CWE | Fix taught | Scanner and rule | Where deeper |
|---|---|---|---|---|
| SQL injection | [A05][a05], [CWE-89][cwe89] | Bind values as parameters. Allow-list any part of the statement that cannot be bound. | Semgrep `appsec-sql-injection`; gosec G201, G202, G701 | [SQL Injection Prevention][sqli-cs] |
| Cross-site scripting | [A05][a05], [CWE-79][cwe79] | Let `html/template` escape by context. Never build HTML by joining strings. | Semgrep `appsec-reflected-xss`; gosec G705 | [html/template][htmltpl]; the edge WAF's rule table in [Part 13 ch.07][waf], which lists CRS 941100 for a script tag and was not run |
| Command injection | [A05][a05], [CWE-78][cwe78] | Start the program with an argument list and no shell. Allow-list the value. | Semgrep `appsec-os-command-injection`; gosec G204, G702 | [A05][a05] |
| Path traversal | [A01][a01], [CWE-22][cwe22] | Open paths through `os.Root`, which refuses paths that leave the directory. | Semgrep `appsec-path-traversal`; gosec G304, G703 | [Go 1.24 release notes][go124] |
| Server-side request forgery | [A01][a01], [CWE-918][cwe918] | Allow-list the hosts. Resolve the name and check the address. Do not follow redirects. Add an egress NetworkPolicy. | Semgrep `appsec-ssrf`; gosec G704 | [SSRF Prevention][ssrf-cs]; [Part 02 ch.06][netpol] |
| XML external entity | [A02][a02], CWE-611 | Disable DTDs wherever the parser allows it. Go's decoder refuses the entity on its own. | No scanner rule is run for it here. | [XXE Prevention][xxe-cs] |
| TLS verification off | [A07][a07], CWE-295 | Keep certificate verification on. Fix the trust store, not the check. | Semgrep `appsec-tls-verification-off`; gosec G402 | [A07][a07] |
| Insecure deserialization | [A08][a08], CWE-502 | Load only formats that cannot run code. Never load a model file from an untrusted source. | Semgrep `appsec-ml-joblib-load`. Bandit B301 covers pickle, and its page does not name joblib. | [Part 12 ch.06][mlserve] |
| Weak hash | [A04][a04], CWE-328 | Use a current digest for integrity. Do not use a weak hash for security. | gosec G401; Bandit B324 | [A04][a04] |
| Error text returned to the caller | [A10][a10], CWE-209 | Return a fixed message and keep the detail in the log. | No rule in this chapter. The review checklist covers it. | [A10][a10] |
| Software supply chain failures | [A03][a03], no CWE taught here | Not taught in this chapter. | The `sca` stage of [Part 07 ch.03][cicd] | [Part 05 ch.03][supply]; [18.05](05-dependency-attacks-and-update-automation.md) |
| Insecure design | [A06][top10], no CWE taught here | Not taught in this chapter. | None. A scanner cannot read a design. | [Part 05 ch.09][platform]; [18.01](01-threat-modelling-as-a-method.md) |
| Logging and alerting failures | [A09][top10], no CWE taught here | Not taught in this chapter. | None here. | [Part 05 ch.08][audit] |
| Broken object-level authorization | [A01][a01], no CWE taught here | Not taught in this chapter. | None here. | [18.07](07-api-security-and-dast.md) |

Each row with a fix is a pattern you can check in your own code. Search for
the sink, follow the value back to its source, and ask which of the three
points in the mental model the code protects. If none of them does, the row
applies to that code.

The baseline in [Part 05 ch.02](../05-security/02-pod-security.md) stops none
of these bugs. It limits what a compromised process can do afterwards. The one
Kubernetes control this chapter runs against a bug class is the egress
NetworkPolicy, and it is for SSRF.

The gosec rule numbers come from the v2.30.0 release, which the guide's CI
pins. The map from rule to CWE is in the [gosec issue map][gosec-map].
A rule number is only a pointer. The CWE is the name you use when you write
the ticket, the exception or the review note.

What changed from 2021: SSRF was rolled into A01 Broken Access Control, A02
Security Misconfiguration rose from #5 to #2, and A03 widened from "Vulnerable
and Outdated Components" to Software Supply Chain Failures
([the 2025 introduction][owasp-intro]). A10 Mishandling of Exceptional
Conditions is a new category with 24 CWEs. The OWASP site gives no release
date for the 2025 list, so this chapter gives none.

## Diagrams

The first diagram follows one request from a caller to the cluster's own API.
The second shows the gate that a pull request passes through. Each has a short
legend under it. Read each one from left to right or top to bottom, and follow
the arrows, not the colours.

### The SSRF chain from a fetch parameter to the kube-apiserver (Mermaid)

The caller supplies a URL to a fetcher pod. The fetcher is the sink: it sends
an outbound request to whatever address the URL names. A partner host on the
allow-list is the intended path. The metadata address and the kube-apiserver
are the paths an attacker wants. Three fixes sit at different layers, and each
one stops a different part of the chain.

```mermaid
flowchart LR
    caller["Caller<br/>sends a url parameter"] --> fetcher["Fetcher pod<br/>builds the outbound request"]
    fetcher -->|"partner host on the allow-list"| partner["Partner API<br/>(allowed)"]
    fetcher -->|"metadata address"| meta["Metadata stand-in<br/>for 169.254.169.254"]
    fetcher -->|"cluster API address"| api["kube-apiserver"]
    fix1["Fix 1: host allow-list<br/>in the fetcher code"]:::fix --- fetcher
    fix2["Fix 2: resolved-address check<br/>before the connection"]:::fix --- fetcher
    fix3["Fix 3: egress NetworkPolicy<br/>default deny, explicit allows"]:::fix --- meta
    fix3 --- api
    classDef fix stroke-width:3px;
```

Legend. The three nodes with a thick border are the fix layers.

- **Fix 1, the host allow-list,** stops a URL that names a host you did not
  intend to reach. It is the first check and the cheapest one.
- **Fix 2, the resolved-address check,** stops a host name that passes the
  allow-list and then resolves to an internal address. The OWASP cheat sheet
  is explicit that an allow-list of domains alone does not stop DNS rebinding,
  so the address the connection will use has to be checked too
  ([SSRF Prevention][ssrf-cs]).
- **Fix 3, the egress NetworkPolicy,** stops the connection at the network
  layer even when the code is wrong. It is the layer that makes the metadata
  address and the kube-apiserver unreachable from a fetcher pod, whatever the
  URL says. The policy itself is taught in
  [Part 02 ch.06](../02-networking/06-network-policies.md).

The code fixes alone are not enough. A fetcher that follows redirects can be
sent from an allowed host to a forbidden one, so redirects stay off. The same
cheat sheet recommends building the request in your own code instead of
passing the URL through, and on AWS it recommends IMDSv2 with IMDSv1 disabled
([SSRF Prevention][ssrf-cs]). The address 169.254.169.254 is why the metadata
path matters: [Part 10 ch.03][cloudid] covers the identity that address hands
out.

### A SAST gate that blocks only new findings (Mermaid)

The gate runs on the pull request diff. It scans the checkout with Semgrep and
reports only findings that are not already in the baseline commit. Any new
finding fails the gate. A finding that a developer suppresses must pass a
separate check on the suppression itself, so the suppression cannot quietly
outlive its reason.

```mermaid
flowchart TD
    diff["Pull request diff"] --> scan["Scan with --error and --baseline-commit"]
    scan --> filter["Keep only findings absent from the baseline"]
    filter --> new{"New findings?"}
    new -- "yes" --> fail["Exit 1: the gate fails"]
    new -- "no" --> pass["Exit 0: the gate passes"]
    scan --> sarif["--sarif-output: a copy for code scanning"]
    diff --> nosem["nosemgrep check: rule, reason and expiry date"]
    nosem -- "missing reason, or expired date" --> fail
```

Legend. Exit 1 is the gate failing, and it is the only failure a finding can
cause. Exit 2 is a fatal error from Semgrep itself, such as a bad rule file or
a broken checkout. Treat exit 2 as a failed gate too, so a broken scanner
cannot pass as a clean one.

## Vulnerability classes and the primitive that removes each

Most injection bugs come from one move: a value from the request is joined
into a string that another program reads as code. A SQL engine, a browser, a
file system, a shell and an XML parser each read structure out of text. The
fix for each class is a primitive that keeps the request value out of that
structure, so the value cannot become code.

The lab runs one Go service twice. `vuln/main.go` has one route per class,
broken on purpose. `fixed/main.go` keeps each route name and job, and changes
only how the request value is used. The [Part 07 ch.03][cicd] [fixture][fixture]
plants a few flaws for a scanner to report. This service is a fuller one in
the same spirit: it keeps the `/books` route and the shell call,
and adds a route for each of the other classes.

Each class below shows the vulnerable lines, the fixed lines, and why the fix
removes the class. The attacks themselves run in
[Reproduce each class](#reproduce-each-class), and the replay against the
fixed build runs in [Fix and replay](#fix-and-replay). The code here is
quoted from the lab script.

| Class | CWE | OWASP 2025 | Primitive that removes it |
|---|---|---|---|
| SQL injection | [CWE-89][cwe89] | A05 | Parameterized query |
| Cross-site scripting | [CWE-79][cwe79] | A05 | Context-aware output encoding |
| Path traversal | [CWE-22][cwe22] | A01 | Directory-bound file access |
| Command injection | [CWE-78][cwe78] | A05 | Program and arguments, no shell |
| XML external entities | CWE-611 | A02 | A parser that does not resolve entities |
| Deserialization | CWE-502 | A08 | Do not load objects from data you did not make |

### SQL injection (CWE-89)

The vulnerable route joins the request value into the statement text. A quote
in the value ends the string, and the rest of the value becomes SQL.

```go
	// CWE-89: the request value is joined into the statement.
	lang := r.URL.Query().Get("lang")
	query := "SELECT title FROM books WHERE lang = '" + lang + "'"
	rows, err := db.Query(query)
```

The fixed route sends the statement and the value separately:

```go
	lang := r.URL.Query().Get("lang")
	rows, err := db.Query("SELECT title FROM books WHERE lang = ?", lang)
```

The OWASP cheat sheet says to define the SQL structure apart from the data and
to bind the values through the database API. It calls manual escaping
["strongly discouraged"][sqli-cs]. Where a structural part cannot be
parameterized, such as a column name, use an allow-list of the values it may
take.

The parameter removes the class, not one payload, because the driver never
parses the value as SQL, whatever characters it holds.

The vulnerable route has a second flaw. On a database error it writes
`err.Error()` into the response, and the fixed route writes the fixed word
`error`. The driver's text can name tables and columns, which is the weakness
[CWE-209][cwe209]. OWASP 2025 files it under A10, Mishandling of Exceptional
Conditions ([A10][a10]).

### Cross-site scripting (CWE-79)

The vulnerable route writes the request value into the page as HTML. A value
that carries a script tag runs in the browser of whoever opens the link.

```go
	// CWE-79: the request value is written into an HTML page as it is.
	name := r.URL.Query().Get("name")
	w.Header().Set("Content-Type", "text/html")
	fmt.Fprintf(w, "<h1>hello %s</h1>\n", name)
```

The fixed route runs the value through a template, parsed once at start-up:

```go
var page = template.Must(template.New("hello").Parse("<h1>hello {{.}}</h1>\n"))

// in the handler:
page.Execute(w, r.URL.Query().Get("name"))
```

The `html/template` package is ["safe against code injection"][htmltpl]. It
escapes each value for the context it lands in, and it trusts the template
author, not the data. The author writes the page once, and every value is
encoded for its place in it. The fix covers the data that follows, not only
the lab's payload.

### Path traversal (CWE-22)

The vulnerable route joins the request value onto a directory, so `..` segments
walk out of it.

```go
	// CWE-22: the request value is joined onto a directory, dots and all.
	name := r.URL.Query().Get("name")
	b, err := os.ReadFile(filepath.Join(*docs, name))
```

The fixed route opens the directory as a root and reads only through it:

```go
	root, err := os.OpenRoot(*docs)
	f, err := root.Open(r.URL.Query().Get("name"))
```

Go 1.24 added `os.Root`. Its methods ["do not permit paths that refer to
locations outside the directory, including ones that follow symbolic links out
of the directory"][go124]. Symlinks are covered as well as `..`, so the route
cannot reach a file outside the directory it opened. The lab shows the `..`
case. It does not plant a symlink, so the symlink behaviour is cited from the
release notes and not run.

### Command injection (CWE-78)

The vulnerable route passes the request value to a shell as part of one command
string. A `;` in the value starts a second command, and the shell runs it.

```go
	// CWE-78: the request value reaches a shell.
	host := r.URL.Query().Get("host")
	out, _ := exec.Command("sh", "-c", "echo checking "+host).CombinedOutput()
```

The fixed route checks the value, then runs a fixed program with the value as
one argument:

```go
	if !hostRe.MatchString(host) {
		http.Error(w, "bad host", http.StatusBadRequest)
		return
	}
	out, _ := exec.Command("echo", "checking", host).CombinedOutput()
```

`exec.Command("echo", "checking", host)` hands three argv entries to the
program. No shell reads the string, so a `;` in `host` is one ordinary
character in one argument. The pattern is a second layer, covered below.

### XML external entities (CWE-611)

A parser that resolves external entities reads the file or URL an entity
names, and puts its contents into the document. The lab's service uses Go's
decoder, and the lab sends it an entity that points at a local file.

```go
	// CWE-611: Go's encoding/xml does not resolve external entities.
	if err := xml.NewDecoder(r.Body).Decode(&doc); err != nil {
```

The fixed build uses the same decoder. Its only change is a cap on the body
size:

```go
	if err := xml.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&doc); err != nil {
```

In the lab the decoder answered with a syntax error and did not return the
file ([step 7](#reproduce-each-class)). That protection is a property of Go's
decoder. The lab wrote no defence for entities, and the cap bounds size, not
entities. OWASP says to ["disable document type definitions (DTDs) whenever
possible"][xxe-cs], and its page does not mention Go. A parser that resolves
external entities, such as libxml2 or a Java parser, is not run in this
chapter. That case is listed under [Cited, not run](#cited-not-run).

### Deserialization (CWE-502)

Deserialization turns stored bytes back into objects. When an attacker controls
the bytes, the reader can be made to build objects of the attacker's choosing,
and some formats run code as they load. OWASP files this under A08, Software
or Data Integrity Failures.

The lab's Go service has no deserialization route, so there is no Go pair.
The case is in the model server, where `predictor.py` line 97 calls
`joblib.load` on an artifact, and the lab's Semgrep rule finds it
([step 24](#bandit-on-the-ml-python)).

The fix is to stop loading objects from data the service did not produce, and
to load a model only from an artifact whose origin has been checked. The
teaching for this class is in [Part 12 ch.06][mlserve]. The finding shows the
class in code the platform team runs. It does not show that the predictor has
been exploited.

### Allow-list and parser limits as a second layer

The primitives remove each class. A second layer limits the damage when a new
route forgets one. The lab uses two kinds.

An allow-list says what a value may be. The command route accepts only letters,
digits, dots and hyphens:

```go
	hostRe   = regexp.MustCompile(`^[A-Za-z0-9.-]{1,253}$`)
```

A limit caps how much the parser reads. The XML route wraps the body, and the
fetch route caps the bytes it copies with `io.LimitReader`.

These layers do not replace the primitive. A pattern is a weaker control than a
placeholder or a root-bound open, and a body cap does not stop entities. Keep
the primitive, then add the limit.

## SSRF: from a fetch parameter to the kube-apiserver

Server-side request forgery is [CWE-918][cwe918]. The server makes a request the
caller chose, from inside the cluster, with the server's network identity.
OWASP folded SSRF into A01, Broken Access Control, in 2025.

The vulnerable route fetches any URL it is given and trusts any certificate:

```go
	// CWE-918: the server fetches any URL the caller names, and trusts any
	// certificate when it does (CWE-295).
	Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}},
	resp, err := client.Get(r.URL.Query().Get("url"))
```

### What the caller reaches

On a cloud node, the address 169.254.169.254 serves the instance metadata,
which can include credentials. [Part 02 ch.06][netpol] blocks egress to it,
and [Part 10 ch.03][cloudid] covers the identity behind it. The lab's kind
cluster has no metadata endpoint, so its stand-in is a Service named
`metadata`, which serves a credential that says it is fake.

The chain has three links, and the lab walks each one in
[Part 2](#part-2-the-ssrf-chain-on-a-kind-cluster-you-own):

1. A fetch parameter. The caller sends `url=...` and the fetcher requests it.
2. The metadata stand-in. The fetcher returns the stand-in's credential to
   the caller (step 27).
3. The kube-apiserver. The fetcher asks `https://kubernetes.default.svc` for
   `/version`, and gets the version. It asks for the secrets in its own
   namespace, and the API server refuses (step 28).

`/version` is readable without a credential because `system:public-info-viewer`
grants read on it. The RBAC reference says the role ["allows read-only access
to non-sensitive information about the cluster"][rbac], and it is bound to
`system:unauthenticated` as well as `system:authenticated`. The fetcher is a
Pod with its service account token not mounted, so its request arrives with no
credential. The authentication reference says such a request is treated as
`system:anonymous` in the group `system:unauthenticated`
([authentication][authn]).

The secrets request fails, and it is worth saying what that shows. RBAC held.
The SSRF reached the API server, but the identity it reached had no right to
the secrets. What leaked is the version, and a route from the Pod into the
control plane that the Pod had no reason to use.

The anonymous access that made `/version` readable can be narrowed. The
authentication reference says the `anonymous` field of an
AuthenticationConfiguration can limit anonymous access to listed paths, and
that it is stable since v1.34 ([authentication][authn]). The page's example
lists `/livez`, `/readyz` and `/healthz`, and not `/version`. The lab does not
set that field, so this chapter did not test it.

### Three layers of fix

No single layer is enough. The fixed build adds three, and each stops a
different path.

**Layer 1: an allow-list of hosts.** The fixed route parses the URL, requires
`http` or `https`, and checks the host against `ALLOWED_HOSTS`. This function
is the sanitizer the Semgrep rule names later:

```go
func allowedURL(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || !allowed[u.Hostname()] {
		return nil, errBlock
	}
	return u, nil
}
```

OWASP advises an allow-list over a deny-list, because a deny-list must name
every bad address and an allow-list names only the good ones. An allow-list of
names alone does not stop DNS rebinding, which layer 2 handles. The lab runs
this layer on the host in [The SSRF fix on the host](#the-ssrf-fix-on-the-host)
and in the cluster in
[The code fix, deployed](#the-code-fix-deployed).

**Layer 2: the resolved address, redirects off, certificate checks on.** A
name on the allow-list can resolve to an internal address. The fixed dialer
checks the address after resolution:

```go
func refuseInternal(network, address string, _ syscall.RawConn) error {
	host, _, _ := net.SplitHostPort(address)
	ip := net.ParseIP(host)
	if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() {
		return errBlock
	}
	return nil
}
```

The client stops following redirects, because `CheckRedirect` returns
`http.ErrUseLastResponse`. Certificate checks stay on, since the fixed
transport does not set `InsecureSkipVerify`.

Read the check for what it refuses: loopback, link-local and the unspecified
address. It does not refuse a private address such as a cluster Service IP, so
that case is for layers 1 and 3. It is also the layer that would catch a
rebinding name, and this chapter did not run one. The lab puts `127.0.0.1` on
the allow-list on purpose, so the address check is what refuses it. That shows
the loopback refusal only. It does not show a name whose answer changes.

OWASP says rebinding needs a resolved-address check. On AWS, OWASP says to move
to IMDSv2 and disable IMDSv1 ([SSRF Prevention][ssrf-cs]). The cloud side is in
[Part 10 ch.03](../10-cloud-and-managed-kubernetes/03-cloud-identity.md).

**Layer 3: default-deny egress.** The network refuses the connection even if
the code is wrong. The lab applies a default-deny NetworkPolicy with explicit
allows, then sends the same requests to the vulnerable build. The pattern is
taught in [Part 02 ch.06](../02-networking/06-network-policies.md), so it is
not repeated here. The manifests are in
[The network control](#the-network-control).

Each layer stops a different path: the allow-list by name, the address check
by destination, and the network by route.

## Static analysis: what it finds and what it misses

Static analysis reads code without running it. It is the cheapest place to
catch a call shape that is wrong wherever it appears. Read each result as a
claim about the code, not as a verdict. Part of the job is deciding, rule by
rule, how far to trust the claim.

The lab scans one vulnerable Go service and one fixed build of it. This
section explains what the scanners do and how to write a rule. The commands and
their output are in the [hands-on section](#hands-on-with-the-bookstore), and
each paragraph below names the step that shows it.

### SAST, DAST, IAST, SCA and secret scanning: what each misses

No single family sees everything. Each one looks at a different layer, and
each misses what its layer does not show.

| Family | Best at | Blind to | Where the guide runs it |
|---|---|---|---|
| SAST | Code paths in source | Runtime and config | [07.03][cicd] step 3, `sast` |
| DAST | Running app responses | Unreached code | [07.03][cicd] step 11, `dast` (ZAP) |
| IAST | Code under real traffic | Code never run | Not run in the guide |
| SCA | Known-vulnerable dependencies | Flaws in code you wrote | [07.03][cicd] step 4, `sca` |
| Secrets | Credentials in known formats | Unknown formats | [07.03][cicd] step 2, `secrets` |

SAST reads the source. It sees a call, its arguments and, within a limited
scope, where a value came from. It cannot see how the service is deployed,
which headers a proxy adds, or what the database returns at run time.

DAST is a black-box approach. It finds weaknesses in a running application by
sending it malicious payloads, and it works without the source code. Its
results point at a request and a response, not at a line. A DAST pass means
that the payloads it sent did not get through. It does not mean the code is
clean, because a path the crawler never reaches stays untested. See the
[OWASP DAST page][dast].

IAST puts sensor modules inside the application. Those modules are software
libraries included in the application code. They observe the code as it
runs, so IAST only sees the paths that a test, a tester or real traffic
exercises. It can run in a production runtime, but it is not run anywhere in
this guide. It is in the table so you can place it. See the
[OWASP IAST page][iast].

SCA covers the component side. It matches the dependencies you ship against
known vulnerabilities. It says nothing about a flaw you wrote yourself. In
the OWASP Top 10:2025, this is the A03 Software Supply Chain Failures
category, which expands the 2021 "Vulnerable and Outdated Components" entry.

Secret scanning looks for credentials that match known formats. A key in an
unusual format, or one built at run time from parts, passes unnoticed. The
OWASP category for hard-coded credentials is A07 Authentication Failures,
under CWE-798, and it is a different question from the injection classes
below.

The OWASP Top 10:2025 groups the injection classes this chapter targets. SQL
injection (CWE-89), OS command injection (CWE-78) and cross-site scripting
(CWE-79) fall under A05:2025 Injection. Path traversal (CWE-22) and
server-side request forgery (CWE-918) fall under A01:2025 Broken Access
Control. A static rule for one of these has to match the shape of the call,
or the flow of data into it, and each family above sees only part of that.

### Engines and what they trade

Four engines appear in this chapter. Each one reads a different language or a
different depth of code, so each one trades coverage for cost in a different
way.

- **Semgrep** runs pattern rules and taint rules that you write in YAML. You
  run it locally, and the rules live in your repository. Its Community Edition
  analyses interactions within a single function. Cross-file and
  cross-function analysis belongs to Semgrep Pro, the Semgrep Code engine. See
  the [Semgrep Pro engine introduction][semgrep-pro].
- **gosec** checks Go pitfalls. Its G701 to G705 rules are taint rules. The
  mapping in the gosec project is G701 to CWE-89, G702 to CWE-78, G703 to
  CWE-22, G704 to CWE-918, and G705 to CWE-79. Its pattern rules include G201
  and G202 (CWE-89), G204 (CWE-78), G304 (CWE-22), G401 (CWE-328), G402
  (CWE-295) and G501 (CWE-327). The guide's CI pins gosec v2.30.0. See the
  [gosec project][gosec].
- **CodeQL** follows data across functions. It runs on GitHub's runners, and
  [07.03][cicd] runs it in the pipeline.
- **Bandit** checks Python. Its B104 test, `hardcoded_bind_all_interfaces`,
  flags a service that binds to every interface.

The engines do not overlap evenly. Semgrep's Community Edition stops at
the function boundary, and CodeQL reaches across functions. Choose by the
question you need answered on each change, not by the feature list.

A decision guide that works for most repositories:

- Run the pattern engine on every pull request. Pattern rules are cheap to
  write and catch the call shapes you already know are wrong.
- Run a data-flow engine per pull request or nightly. Choose per pull request
  when a missed flow would reach a release soon, and nightly when the scan is
  slow for your repository.
- Run one linter per language: gosec for Go, Bandit for Python. A linter
  catches the language's own pitfalls, which a general rule set does not
  cover well.

This chapter gives no timings. The lab measured none, so do not size a
schedule from this page. Measure the scan on your own repository and set the
schedule from that number.

### Taint: source, propagator, sink, sanitizer

A pattern rule matches a shape. A taint rule follows a value. It starts at a
source, a place where untrusted data enters. It follows the value through
propagators, operations that carry it onward. It reports when the value
reaches a sink, a call that must not receive it. A sanitizer breaks the
chain: a value that passes through it is no longer tainted.

The lab shows the difference on the same service
([steps 11 and 12](#scan-the-vulnerable-service)). The 07.03 rules are pattern
rules, and running them on the vulnerable service reports one result, the
shell call at `vuln/main.go` line 86. The rule `bookstore-sql-string-concat`
matches a call of the form `$DB.Query($Q + ..., ...)`. It finds a query that
is concatenated inside the call. The vulnerable route builds the query in a
variable first and calls `db.Query(query)`, so the rule does not match it.

The taint rule `appsec-sql-injection` reports that same call at line 52. It
needs only a source and a sink:

```yaml
  - id: appsec-sql-injection
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value reaches the SQL statement text (CWE-89, A05:2025). Put
      the value in a placeholder argument instead of the statement string.
    metadata:
      cwe: "CWE-89"
      owasp: "A05:2025 Injection"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sinks:
      - patterns:
          - pattern: $DB.Query($Q, ...)
          - focus-metavariable: $Q
```

The source is a request parameter, written `$R.URL.Query().Get(...)`. The
sink is the first argument of `$DB.Query`, and `focus-metavariable` narrows the
finding to that argument. The rule lists no propagators, and the lab did not
need any. The finding at line 52 passes through two assignments and a `+`.
The path-traversal finding at line 75 passes through a call to
`filepath.Join`. The lab shows that the value kept its taint on these paths. It
does not show the engine's rules for every kind of operation, so test the paths
your own code takes.

A sanitizer breaks the chain. The `appsec-ssrf` rule names `allowedURL(...)`,
and [step 13](#scan-the-vulnerable-service) removes that name from a copy of
the rule and runs it on the fixed build. The fixed build is then reported at
`fixed/main.go` line 162. The flow was always there. The sanitizer is what
makes the rule accept it. So a sanitizer pattern that is too broad, or too
narrow, changes the result in either direction, and each sanitizer needs its
own test.

Taint analysis is only as good as the sink list. A sink you did not write
produces no result. Read a taint rule's source, sink and sanitizer as separate
claims, and test each one.

### Writing a rule and its tests

A rule is a YAML file. The lab's rule file is `appsec.yaml`, and each rule in
it has an id, a message, a language, a severity, and a pattern or taint
block. Keep the rule and its tests in the same change. A rule without a test
is a claim that nothing checks.

Semgrep finds a rule's test file from the rule file's name and the target
language. The lab's test file is `tests/appsec.go`, for the `appsec.yaml`
rule file. Annotations in the test file set the expectation:

- `// ruleid: <rule-id>` on a line means the rule must report a finding on
  the next line.
- `// ok: <rule-id>` on a line means the rule must report nothing on the next
  line.
- `todoruleid` and `todook` record a known gap without failing the run.

The lab's tests for the SQL rule hold the vulnerable shape and two safe ones:

```go
func sqlCases(db DB, r *http.Request) {
	lang := r.URL.Query().Get("lang")
	query := "SELECT title FROM books WHERE lang = '" + lang + "'"
	// ruleid: appsec-sql-injection
	db.Query(query)
	// ok: appsec-sql-injection
	db.Query("SELECT title FROM books WHERE lang = ?", lang)
	// ok: appsec-sql-injection
	db.Query("SELECT title FROM books")
}
```

Use `ok` lines to tune a rule as well as to check it. Each time a rule flags
safe code, add an `ok` line for that shape and then change the pattern until
the line passes. The test stays in the repository and keeps the fix honest.

The SSRF rule shows the first of the two lessons below, and the XSS rule the
second:

```yaml
  - id: appsec-ssrf
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value is the URL the server fetches (CWE-918, A01:2025).
      Check the host against an allow list with allowedURL first.
    metadata:
      cwe: "CWE-918"
      owasp: "A01:2025 Broken Access Control"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sanitizers:
      - pattern: allowedURL(...)
    pattern-sinks:
      - patterns:
          - pattern: "($C : *http.Client).Get($U)"
          - focus-metavariable: $U
      - patterns:
          - pattern: http.Get($U)
          - focus-metavariable: $U
```

Two design reasons shaped the lab's rules. The lab did not record either one
as a run, so test your own sinks:

- An untyped call pattern can match too much. `$C.Get($U)` also matches the
  query-string read `r.URL.Query().Get(...)`, which is not an outbound HTTP
  call. The lab types the receiver as `($C : *http.Client).Get($U)`. The
  pattern is quoted because it contains a colon followed by a space, which
  YAML would read as a mapping.
- A sink can match safe calls. An XSS sink on `Fprintf` also matches calls that
  print upstream data. The lab's `metavariable-regex` requires the format
  string to start with `"<`, to keep those out.

The lab runs its tests as `semgrep --test --config . tests`, with the rules in
the current directory and the test targets in their own directory. The testing
page also describes keeping rules and targets in separate directories.

Semgrep's rule testing page describes the same annotation convention. See
[testing rules][sg-test].

Keep the test file small. Put the vulnerable shape, the fixed shape and the
near misses that caused a false positive in the same file, so a reader sees
the whole decision in one place.

## A gate that blocks only new findings

A gate that fails on every finding in the repository gets switched off in the
first week. A gate that fails on new findings only is one a team can keep. It
reports what a change adds, and it leaves old findings to a list that is
worked down over time.

Semgrep has two options that give this behaviour. `--baseline-commit` shows
only the results that are not in the commit you name. `--error` makes the scan
exit with code 1 when it finds anything. Without `--error`, a scan with
findings still exits 0, so the gate passes. Exit code 2 is a fatal error, and
your pipeline should treat it as a failure, not as a pass, so a broken scanner
cannot pass as a clean one.

### Baseline and new-findings-only

The baseline is a commit hash. Semgrep shows only the results that are not in
that commit. The option aborts in three cases, and the gate should fail when
it does rather than fall back to a full scan:

- the directory is not a git repository;
- the working tree has unstaged changes;
- the commit hash does not exist.

A CI checkout needs the history to find the hash. A default checkout fetches
one commit, so the baseline commit is not there. Set `fetch-depth: 0` on
`actions/checkout`, which fetches all history for all branches and tags. See
the [checkout action][checkout]. The `persist-credentials: false` setting keeps
the token out of the local git config, and it belongs on the same step. The
Semgrep CLI reference lists the flags and their exit behaviour. See the
[CLI reference][sg-cli].

The lab's gate follows this rule, and the hands-on section shows the gate
failing on a deliberate change and passing on a change that adds nothing
([The gate](#the-gate-a-baseline-and-a-pull-request)).

The gate is a decision record, and this chapter writes its own. It is this
chapter's policy, not a Semgrep rule:

1. Block a pull request when it adds a new `ERROR` finding from a rule that has
   a passing test in the same repository.
2. Warn, and do not block, on a new finding from any other rule. A rule
   without a passing test is a rule nobody has shown works.
3. Put every existing finding on a burn-down list. Each entry has an owner and
   a date. The list is reviewed on a schedule, and the entry closes when the
   finding is fixed, tuned away or suppressed under the policy below.

The lab's command is the simpler form of this policy. It fails on any new
finding, whatever its severity. The `--severity` option, which the CLI
reference lists, only approximates the policy. It filters by a rule's severity
and cannot say that a rule has a passing test. A test-aware gate needs a list of
the rule ids that passed their tests, for example an `--include-rule` list
generated from the test run. The lab ran neither form, and it did not run a
separate warn-only scan.

The record keeps three things apart. A new finding is a change to the code and
it blocks. A rule without a test is a change to the rules and it warns. Legacy
debt is an inherited list with owners, and it does not block a change that
does not touch it.

Keep the gate's policy in the repository, next to the rules it governs. A
reviewer should be able to read the gate, the baseline commit, the suppression
rules and the list of excluded paths in one place. When the gate blocks a
merge, that place should answer three questions: which finding is new, which
rule reported it, and whether a suppression covers it.

### Suppression policy

Semgrep honours an inline suppression. A comment that contains `nosemgrep` on
the line of a match, or on the line above it, hides that finding. A
`nosemgrep: RULE_ID` comment names the rule, and a comma-separated list names
several. The docs say to reference a rule id with its namespace, for example
`configs.rule-id-3`. The lab's id is the bare `appsec-tls-verification-off`
only because its config file sits in the current directory. When the rules live
elsewhere, such as `ci/semgrep/appsec.yaml`, the `check_id` in the JSON output
carries a path prefix. Copy the id from that `check_id` field, and the comment
will match. See the [ignoring files and code docs][sg-ignore].

A suppressed finding is recorded only in Semgrep AppSec Platform, where you sign
in and enable the setting "Allow inline comments to disable Semgrep". There it
appears with its triage state set to Ignored. The lab ran the OSS CLI with no
login, and the CLI prints nothing for a suppressed finding unless you pass
`--disable-nosem`. The gate built here therefore keeps no record of a
suppressed finding. The comment in the code is the only trace, and the
suppression check reads it.

Semgrep honours any such comment, whatever the comment says. That is the gap
this policy closes. Each suppression must name its rule, carry a reason, and
carry a date, and a check outside Semgrep must fail when either of the last
two is missing or the date has passed. The lab's form is a comment like this
one:

```go
// nosemgrep: appsec-tls-verification-off -- until=YYYY-MM-DD reason=<why>
```

The lab's `suppress` directory tests it in two steps
([steps 21 and 22](#a-suppression-that-has-to-explain-itself)). First, a
comment that names another rule does not suppress this one. Running the same
scan with `--disable-nosem` then reports the suppressed findings too, so the
count with and without the comments shows what the comments hide. Second, the
lab's `suppression_check` is a helper, not a Semgrep command. It reads each
`nosemgrep` comment and fails on one with no reason, or with a date that has
passed. Your own check can be a script in the same spirit, run in CI after the
scan. Neither the policy nor the check is a Semgrep feature.

The policy in short. A suppression is a comment with the rule id, a reason, a
date and an owner. The date is no later than the review in the lifecycle
below. The check fails the build when any of these is missing. A suppression
without a reason is not a suppression, it is a finding that someone is
hiding. The lab's check reads the reason and the date. It does not read an
owner, so a check of your own has to add that.

Path-wide exclusions are a different tool. A `.semgrepignore` file, or a
`paths` block in a rule, excludes whole files or folders from the scan
([ignoring files][sg-ignore]). Use one only for generated code or vendored
code. A path exclusion hides every future finding in those files, so it needs
the same reason and the same end date as a comment.

### The false-positive lifecycle

Every false positive goes through the same five stages. Each stage leaves a
record, so the next reviewer can see what was decided and why.

**Claim.** Someone says a finding is wrong. Record the claim on the finding
itself: the rule id, the file and the line, and the reason the author thinks
the code is safe. A claim with no reason is not yet a claim the team can act
on.

**Reproduce.** Run the rule on the code and confirm the finding, then run it
on a minimal copy of the same shape. If the finding does not reproduce, the
claim is closed and the record says why. If it reproduces, you now know
whether the problem is the code or the rule.

**Fix or tune.** Fix the code if the finding is real. If the rule is wrong,
tune the rule and add an `ok` test for the shape that caused the false
positive. The test is the proof that the tune holds, and it stays in the
repository after the claim closes. A tune that has no test will come back.

**Suppress with a reason, a date and an owner.** Some findings cannot be
fixed or tuned in time, or a rule cannot tell the safe case from the unsafe.
Suppress those with an inline `nosemgrep` comment that carries a reason, a
date and an owner, and let the suppression check enforce the format. An
exception that outlives its reason is the same risk as no review at all.

**Review at the date.** When the date passes, the suppression stops counting
and the finding returns to the queue. The check fails, so the review is not
optional. Review the entry before the date: fix it, retune it, or write a new
suppression with a new reason and a new date. Renewing without a new reason
is the failure this stage exists to stop.

For how the guide tracks exceptions with an expiry, see [07.03][cicd], which
enforces an expiry in its own pipeline, and
[05.09][platform], which keeps the exceptions registry and the review that
goes with it.

## Hands-on with the Bookstore

**Run it with its script.** The blocks below show what
[labs/18-06.sh](../examples/security-lab/labs/18-06.sh) runs, so do not paste
them as they stand.
From the root of the repository:
`bash full-guide/examples/security-lab/labs/18-06.sh`.
It needs a `kind-` context on a cluster you own.

This lab runs the attacks from this chapter against a small Go service. The
service has the bugs this chapter covers. You run each attack yourself, and
only then read the rule that would catch it. Every attack step is labelled
deliberate, and the output shown here is copied from the lab's captured run.
Steps are numbered as the script numbers them.

### Lab header

- **Tier A.** The script runs against a kind cluster whose kubectl context
  starts with `kind-`, and it refuses to start on any other context. Part 1 does
  not use the cluster, but the script checks for it first. Part 2 uses it. The
  recorded node runs Kubernetes v1.37.0, with kubectl v1.37.2 and kind
  v0.33.0. Part 1 also needs Docker, `curl`, `jq`, `git` and Python 3. Run the
  lab only against a cluster you own.
- **Tools.** Go 1.27.5, with the SHA-256 that go.dev publishes checked in the
  script ([downloads][godl]). Semgrep 1.189.0, run from its image by digest,
  `sha256:2408c330d17e5454690bb878ecbe48161ca20dca131c763128f0dc4b01e27d40`.
  Bandit 1.9.4, installed from a hash-locked requirements file. The module
  modernc.org/sqlite v1.64.0, checked by `go.sum`. The script pins a Go
  checksum for Linux and macOS on amd64 and arm64. The recorded run used
  linux-amd64, and the other three were not run.
- **Script and transcript.**
  [`labs/18-06.sh`](../examples/security-lab/labs/18-06.sh) runs every step
  below. Its recorded output is
  [`evidence/18-06.txt`](../examples/security-lab/evidence/18-06.txt). It
  came from attempt 1 of the [workflow run 48643146245][run] with
  `cluster=kind`, on an Ubuntu 26.04.1 LTS runner with 4 vCPU and Docker
  29.4.2. The script took about 2 minutes, in 31 steps. To repeat the run on a
  runner you own:

  ```sh
  gh workflow run lab-on-runner.yml -f script=18-06 \
    -f chapter=18-devsecops-practice/06-application-security-for-platform-engineers.md \
    -f cluster=kind
  ```

- **Cleanup.** The script creates the namespace `p18-06-lab`, the three images
  `p18-06-vuln:lab`, `p18-06-fixed:lab` and `p18-06-standin:lab`, and a
  temporary directory. It removes them on exit. It asks for the namespace
  deletion with `--wait=false`, so the command returns without waiting for the
  namespace to finish terminating.
- **A kind node is a container.** It shares the lab host's kernel. The
  vulnerable service runs on the lab host, bound to `127.0.0.1`, and in
  `p18-06-lab`, which carries the Pod Security labels at `restricted` and the
  baseline from [Part 05 ch.02](../05-security/02-pod-security.md). The only
  command an attack injects is `echo INJECTED`. The credential the stand-in
  serves is labelled fake. Nothing reaches a cloud, and no third-party image
  runs in the cluster, because the script builds all three from `scratch`.
- **Markers.** The vulnerable service is Go source in a `go` fence, not a
  manifest, so it needs no insecure-on-purpose marker. It is lab-only. The
  manifests in Part 2 are complete and carry the baseline, so none is marked
  either. The insecure part is the vulnerable image, which runs only in
  `p18-06-lab`, never in `bookstore` or `default`.
- **What did not work the first time.** Run 1 failed: Docker created the
  bind-mount directory `app/` as root, so the script could not write the Go
  sources into it, the compile failed, and 36 of the script's own checks
  failed. The Deployments then waited out five 180-second rollout timeouts for
  images that had never been built, and the run was cancelled after about 20
  minutes. The script now makes `app/` before Docker can. Run 2 failed one
  check on a stale pattern: it looked for the HTTP status on the same line as
  the response body, and the output prints it on the next line. Runs 3 and 4
  passed, and run 4 is the transcript this chapter uses.

The commands below are extracts from a bash script, `18-06.sh`, and are meant to
run through it. They use `${PIPESTATUS[0]}` and `[[ ]]`, which are bash-only,
and variables the script sets, such as `$work`, `$SEMGREP_IMAGE` and
`$SQLITE_VERSION`. Pasted into zsh, the `exit=` lines print empty. They use
four helpers that the script defines. `sha256_of` prints a file's SHA-256 and
appears in step 1. `semgrep` runs the pinned image against the files in the
work tree, and `findings` prints one `file:line rule` line for each result:

```sh
semgrep() {
  local rel=""
  case "$PWD" in "$work/app"*) rel=${PWD#"$work/app"} ;; esac
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e SEMGREP_SEND_METRICS=off \
    -v "$work/app:/src" -w "/src$rel" "$SEMGREP_IMAGE" semgrep "$@"
}
findings() { jq -r '.results[] | "\(.path):\(.start.line) \(.check_id)"'; }
```

The fourth, `suppression_check`, appears in step 22, under
[a suppression that has to explain itself][sec-suppress].

### Part 1: the tools and the vulnerable service

**Step 1** pins each tool to a release and checks it. The Go archive is
compared with the SHA-256 that go.dev publishes for it, and the script stops
if the two differ. The variables `$gofile` and `$gosum` come from the script's
choice of archive for the host:

```sh
curl -fsSL -o "$gofile" "https://go.dev/dl/$gofile"
echo "$gosum  $gofile (published by go.dev)"
echo "$(sha256_of "$gofile")  $gofile (downloaded)"
[ "$(sha256_of "$gofile")" = "$gosum" ] && echo "checksum matches" || echo "CHECKSUM MISMATCH"
```

<!-- gate: output -->
```
174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91  go1.27.5.linux-amd64.tar.gz (published by go.dev)
174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91  go1.27.5.linux-amd64.tar.gz (downloaded)
checksum matches
```

Check the Go version:

```sh
go version
```

<!-- gate: output -->
```
go version go1.27.5 linux/amd64
```

The Semgrep image is pulled by its digest, not by a tag, so the scanner you
run is the one whose digest you pinned. Print the pinned image and the
Semgrep version:

```sh
echo "$SEMGREP_IMAGE" && docker pull -q "$SEMGREP_IMAGE" >/dev/null && semgrep --version
```

<!-- gate: output -->
```
semgrep/semgrep@sha256:2408c330d17e5454690bb878ecbe48161ca20dca131c763128f0dc4b01e27d40
1.189.0
```

Bandit is installed into a virtual environment. The `--require-hashes` flag
makes pip refuse any package whose hash is not in `req.lock`:

```sh
python3 -m venv venv && ./venv/bin/pip install -q --require-hashes -r req.lock 2>&1 | tail -3; ./venv/bin/bandit --version | head -1
```

<!-- gate: output -->
```
bandit 1.9.4
```

**Step 2** adds the pinned SQLite module to the Go module, then builds three
binaries: `vuln`, the vulnerable service; `fixed`, the same service with the
fixes applied, which the later steps replay the attacks against; and
`standin`, a stand-in process that serves fixed text. Each build sets
`CGO_ENABLED=0`.

```sh
go get modernc.org/sqlite@$SQLITE_VERSION 2>&1 | tail -1
for d in vuln fixed standin; do CGO_ENABLED=0 go build -o "../bin/$d" "./$d" && echo "built $d"; done
```

<!-- gate: output -->
```
go: added modernc.org/sqlite v1.64.0
built vuln
built fixed
built standin
```

The script then starts `vuln` on `127.0.0.1:18081` and `standin` on
`127.0.0.1:18090`. The `/file` route serves a `docs/` directory that holds
`ch1.txt`. A `secret.txt` sits next to `docs/`, outside it, and the route is not
meant to serve it.

### Reproduce each class

Steps 3 to 7 run one attack for each class. Each one is a deliberate attack,
and the script labels it as one. The code behind each route is in the
[vulnerability classes][sec-classes] section.

**Step 3, deliberate: SQL injection (CWE-89).** The `lang` parameter goes into
a SQL query. The first request is the ordinary one. In the second, the payload
closes the string and adds a `UNION SELECT` that reads `name` and `token` from
the `users` table. The token it returns is labelled fake. OWASP puts CWE-89
under [A05 Injection][a05]. See [CWE-89][cwe89].

```sh
curl -s 'http://127.0.0.1:18081/books?lang=en'
curl -s -G http://127.0.0.1:18081/books --data-urlencode "lang=x' UNION SELECT name || ':' || token FROM users --"
```

<!-- gate: output -->
```
Dune
admin:FAKE-TOKEN-NOT-A-REAL-SECRET
```

**Step 4, deliberate: reflected cross-site scripting (CWE-79).** The `name`
value comes back in the page without escaping, so the script tag is returned as
HTML. A browser that loads the page would run it. OWASP lists this under [A05
Injection][a05]. See [CWE-79][cwe79].

```sh
curl -s -G http://127.0.0.1:18081/hello --data-urlencode 'name=<script>alert(1)</script>'
```

<!-- gate: output -->
```
<h1>hello <script>alert(1)</script></h1>
```

**Step 5, deliberate: path traversal (CWE-22).** The first request reads the
file the service means to serve. The second uses `../` to climb out of `docs/`
and read a file next to it. OWASP puts CWE-22 under [A01 Broken Access
Control][a01]. See [CWE-22][cwe22].

```sh
curl -s 'http://127.0.0.1:18081/file?name=ch1.txt'
curl -s 'http://127.0.0.1:18081/file?name=../secret.txt'
```

<!-- gate: output -->
```
chapter one: a book about Kubernetes
FAKE-SECRET-NOT-REAL: this file is outside docs/
```

**Step 6, deliberate: command injection (CWE-78).** The `host` value reaches a
shell. The semicolon ends the first command, and the second one, `echo
INJECTED`, runs. OWASP lists CWE-78 under [A05 Injection][a05]. See [CWE-78][cwe78].

```sh
curl -s -G http://127.0.0.1:18081/lookup --data-urlencode 'host=example.org; echo INJECTED'
```

<!-- gate: output -->
```
checking example.org
INJECTED
```

**Step 7, deliberate: an XML external entity (CWE-611), which Go refuses.**
The first request declares an external entity that points at
`file:///etc/hostname`. Go refuses the entity, so the request fails with a
syntax error and does not return the file. The second request is a plain
document with no DTD, and it works. OWASP lists CWE-611 under A02 Security
Misconfiguration ([A02][a02]).

```sh
curl -s -X POST --data '<?xml version="1.0"?><!DOCTYPE d [<!ENTITY x SYSTEM "file:///etc/hostname">]><d><title>&x;</title></d>' http://127.0.0.1:18081/xml
curl -s -X POST --data '<d><title>plain</title></d>' http://127.0.0.1:18081/xml
```

<!-- gate: output -->
```
XML syntax error on line 1: invalid character entity &x;
title="plain"
```

### The rules and their tests

Steps 8 to 10 write the rules and test them before anything is scanned. The
rules live in `appsec.yaml`, and the tests in `tests/appsec.go` and
`tests/appsec.py`. The two rules shown in
[Taint](#taint-source-propagator-sink-sanitizer) and
[Writing a rule and its tests](#writing-a-rule-and-its-tests) are two of the
seven. The `semgrep --test` page ([testing rules][sg-test]) has the full
annotation format.

**Step 8** lists the rule IDs, then checks that the file is valid:

```sh
grep -E '^  - id:' appsec.yaml
```

<!-- gate: output -->
```
  - id: appsec-sql-injection
  - id: appsec-os-command-injection
  - id: appsec-path-traversal
  - id: appsec-reflected-xss
  - id: appsec-ssrf
  - id: appsec-tls-verification-off
  - id: appsec-ml-joblib-load
```

```sh
semgrep --validate --config appsec.yaml 2>&1 | grep 'Configuration is'
```

<!-- gate: output -->
```
Configuration is valid - found 0 configuration error(s), and 7 rule(s).
```

**Step 9** runs every annotation under `tests`, with the rules taken from the
current directory. A pass means each `ruleid` line has a finding and each `ok`
line has none. The seven tests are one per rule.

```sh
semgrep --test --config . tests 2>&1 | tail -3
```

<!-- gate: output -->
```
7/7: ✓ All tests passed
No tests for fixes found.
```

**Step 10, deliberate: a failing test.** The script copies the test file into
`tests-broken` and changes the `ruleid` annotation on the SQL line to `ok`, so
the annotation says the rule must be silent on a line that is vulnerable:

```sh
sed 's|// ruleid: appsec-sql-injection|// ok: appsec-sql-injection|' tests/appsec.go > tests-broken/appsec.go
semgrep --test --config . tests-broken 2>&1 | grep -E 'did not pass|appsec-sql|missed lines' ; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
5/6: 1 unit tests did not pass:
    ✖ appsec-sql-injection
    missed lines: [], incorrect lines: [17]
exit=1
```

The test run fails, and the exit status is 1. Line 17 of the test file is the
`db.Query(query)` call. The rule reports it, the annotation said it should not,
and the runner counts that as a failure. The rule is right and the test is
wrong. A test run that exits 1 is what stops a wrong annotation from passing
review.

### Scan the vulnerable service

**Step 11** runs the Bookstore rules from [chapter 07.03][cicd] against the
vulnerable service. The script copies `bookstore.yml` and `vuln/main.go` into a
directory named `oldrules` and runs from there:

```sh
cd oldrules && semgrep scan --quiet --json --config bookstore.yml vuln | findings; cd ..
```

<!-- gate: output -->
```
vuln/main.go:86 bookstore-shell-from-request
```

The Bookstore rules find one thing, the call on line 86. They miss the SQL call,
because the query is built in a variable first. The taint rules in
`appsec.yaml` follow an input from where it enters the program to where it is
used.

**Step 12** runs the taint rules against both builds:

```sh
semgrep scan --quiet --json --config appsec.yaml vuln fixed | findings
```

<!-- gate: output -->
```
vuln/main.go:52 appsec-sql-injection
vuln/main.go:69 appsec-reflected-xss
vuln/main.go:75 appsec-path-traversal
vuln/main.go:86 appsec-os-command-injection
vuln/main.go:107 appsec-tls-verification-off
vuln/main.go:109 appsec-ssrf
```

Six findings, all in `vuln/`. The `fixed/` build has none. Each rule carries a
CWE and an OWASP label in its metadata. The lab prints them with `jq`:

```sh
semgrep scan --quiet --json --config appsec.yaml vuln | jq -r '.results[] | "\(.check_id) \(.extra.metadata.cwe) \(.extra.metadata.owasp)"'
```

<!-- gate: output -->
```
appsec-sql-injection CWE-89 A05:2025 Injection
appsec-reflected-xss CWE-79 A05:2025 Injection
appsec-path-traversal CWE-22 A01:2025 Broken Access Control
appsec-os-command-injection CWE-78 A05:2025 Injection
appsec-tls-verification-off CWE-295 A07:2025 Authentication Failures
appsec-ssrf CWE-918 A01:2025 Broken Access Control
```

These labels match the [table at the top of the chapter](#threats-and-controls).
Disabled certificate checks are CWE-295, which OWASP files under
[A07:2025 Authentication Failures][a07].

**Step 13** shows that the sanitizer is what clears the SSRF path. The script
copies the fixed service and the rules into `nosan/`, and replaces the
sanitizer name in the copy of the rule:

```sh
sed 's|allowedURL(...)|neverCalled(...)|' appsec.yaml > nosan/appsec.yaml
cd nosan && semgrep scan --quiet --json --config appsec.yaml fixed | findings; cd ..
```

<!-- gate: output -->
```
fixed/main.go:162 appsec-ssrf
```

Step 12 showed no finding in `fixed/`. The only difference here is the
sanitizer's name, so the call to `allowedURL` is what the rule looks for.

### Fix and replay

**Step 14** starts the fixed build on port 18082 with
`ALLOWED_HOSTS=127.0.0.1`, and replays every attack against it. Each `curl`
prints the response body, then the HTTP status on its own line.

```sh
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/books --data-urlencode "lang=x' UNION SELECT name || ':' || token FROM users --"
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/books?lang=en'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/hello --data-urlencode 'name=<script>alert(1)</script>'
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/file?name=ch1.txt'
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/file?name=../secret.txt'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/lookup --data-urlencode 'host=example.org; echo INJECTED'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/lookup --data-urlencode 'host=example.org'
```

<!-- gate: output -->
```
HTTP 200
Dune
HTTP 200
<h1>hello &lt;script&gt;alert(1)&lt;/script&gt;</h1>
HTTP 200
chapter one: a book about Kubernetes
HTTP 200
not found
HTTP 404
bad host
HTTP 400
checking example.org
HTTP 200
```

Read the output in pairs. The first pair is the SQL injection. Its body is
empty and the status is 200, so the injected query returns no row. The second
pair is the normal lookup, which returns `Dune`. The script tag comes back
encoded as `&lt;script&gt;`, so it shows as text. The traversal request for
`../secret.txt` gets `not found` with HTTP 404. The host with a `;` in it gets
`bad host` with HTTP 400. The clean host gets a normal answer.

### The SSRF fix on the host

**Step 15, with one deliberate attack,** shows the first two layers of the
SSRF fix on the lab host. The stand-in for the metadata endpoint listens on
port 18090. The vulnerable build is on port 18081 and the fixed build on
18082, and the fixed build lists `127.0.0.1` as an allowed host on purpose.
The first request is the deliberate attack: the vulnerable build hands the
stand-in's credential to the caller.

```sh
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18081/fetch --data-urlencode 'url=http://127.0.0.1:18090/latest/meta-data/iam/security-credentials/lab-role'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/fetch --data-urlencode 'url=http://169.254.169.254/latest/meta-data/'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/fetch --data-urlencode 'url=http://127.0.0.1:18090/latest/meta-data/iam/security-credentials/lab-role'
```

<!-- gate: output -->
```
upstream status 200
{"AccessKeyId":"FAKE-NOT-A-CREDENTIAL","SecretAccessKey":"FAKE-NOT-A-CREDENTIAL"}
HTTP 200
host not allowed
HTTP 403
upstream error
HTTP 502
```

The vulnerable build returns the fake credential with HTTP 200. The fixed
build refuses the link-local metadata address with `host not allowed` and
HTTP 403. That is layer 1, the host allow-list. The third request names the
loopback address 127.0.0.1, which the allow-list admits. The fixed build does
not stop it with the 403 message. It gets past the host check and fails at the
upstream call, with `upstream error` and HTTP 502. The response does not say
which check fired. The code does: the only place the fixed build refuses
loopback after the allow-list is `refuseInternal`, the dialer's check from
[layer 2](#three-layers-of-fix).

This runs only the loopback case. A name that resolves to an address that
changes between calls, which is what DNS rebinding is, is not run here.

### The gate: a baseline and a pull request

**Step 16** rescans the fixed build with `--error`. That flag makes Semgrep
exit with 1 when there are findings. Without it, a scan with findings exits 0
([CLI reference][sg-cli]). This is the scan the pull request job runs:

```sh
semgrep scan --quiet --error --config appsec.yaml fixed; echo "exit=$?"
```

<!-- gate: output -->
```
exit=0
```

**Step 17** builds a baseline. It accepts the findings that already exist and
fails the build on a new one. The script makes a repository with one commit for
the legacy code, tagged `legacy`. The `.gitignore` leaves out three of the
lab's working copies: `nosan/`, `tests-broken/` and `oldrules/`.

```sh
git init -q -b main && printf 'nosan/\ntests-broken/\noldrules/\n' > .gitignore && git add -A && git commit -qm 'legacy: the findings already in the code' && git tag legacy && git log --format='%s'
```

<!-- gate: output -->
```
legacy: the findings already in the code
```

It then adds a second commit that a pull request would bring in, a route that
reads a file from a caller's name:

```go
package main

import (
	"net/http"
	"os"
	"path/filepath"
)

func init() {
	http.HandleFunc("/export", func(w http.ResponseWriter, r *http.Request) {
		b, _ := os.ReadFile(filepath.Join("exports", r.URL.Query().Get("file")))
		w.Write(b)
	})
}
```

```sh
git add vuln/export.go && git commit -qm 'a Pull Request adds an export route' && git log --format='%s'
```

<!-- gate: output -->
```
a Pull Request adds an export route
legacy: the findings already in the code
```

The full scan of the tree now finds seven results:

```sh
semgrep scan --quiet --json --config appsec.yaml vuln fixed | findings | wc -l
```

<!-- gate: output -->
```
7
```

Six are the ones from step 12. The seventh is in `vuln/export.go`, which the
new commit adds.

**Step 18, deliberate: the gate fails.** The gate compares the tree with the
`legacy` commit:

```sh
semgrep scan --quiet --error --json --baseline-commit legacy --config appsec.yaml vuln fixed | findings; echo "exit=${PIPESTATUS[0]}"
```

<!-- gate: output -->
```
vuln/export.go:11 appsec-path-traversal
exit=1
```

`--baseline-commit` reports only results that are not found in the commit you
name ([CLI reference][sg-cli]). The six legacy findings are hidden. The one
finding the pull request adds is shown, and it fails the build. The
`PIPESTATUS` form reports Semgrep's exit code, not the exit code of the
`findings` helper.

**Step 19** shows that a pull request that adds nothing passes the same gate.
With `HEAD` as the baseline, no result is new:

```sh
semgrep scan --quiet --error --baseline-commit HEAD --config appsec.yaml vuln fixed; echo "exit=$?"
```

<!-- gate: output -->
```
exit=0
```

The baseline needs the commit in the clone. The Semgrep CLI reference says
`--baseline-commit` aborts if the directory is not a git repository, if there
are unstaged changes, or if the hash does not exist. A CI job therefore needs
the full history. The workflow below shows one way to wire the gate and the
upload. It is cited, not run: the lab did not execute it. Every action is
pinned to the full commit SHA that this repository's own workflows already use,
and the `upload` job is the only one that holds `security-events: write`.

```yaml
# Cited, not run. The lab did not execute this workflow.
name: appsec-gate
on:
  pull_request:
permissions:
  contents: read
jobs:
  scan:
    runs-on: ubuntu-latest
    container:
      image: semgrep/semgrep:1.189.0@sha256:2408c330d17e5454690bb878ecbe48161ca20dca131c763128f0dc4b01e27d40
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Write SARIF
        run: semgrep scan --quiet --config appsec.yaml --sarif-output=semgrep.sarif vuln fixed >/dev/null
      - uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: semgrep-sarif
          path: semgrep.sarif
      - name: Gate on new findings
        env:
          BASE: ${{ github.event.pull_request.base.sha }}
        run: semgrep scan --quiet --error --baseline-commit "$BASE" --config appsec.yaml vuln fixed
  upload:
    needs: scan
    if: ${{ !cancelled() }}
    runs-on: ubuntu-latest
    permissions:
      contents: read
      security-events: write
      actions: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2
        with:
          name: semgrep-sarif
      - uses: github/codeql-action/upload-sarif@9b3254085494b55a0f7c4c2b3d2d52cc712ce370 # v4.39.1
        with:
          sarif_file: semgrep.sarif
          category: semgrep
```

The scan job gets read access to the repository and nothing more. The SARIF is
written before the gate step, so a failing gate still leaves the file for the
upload job, and `!cancelled()` lets the upload job run after a failed scan.
`fetch-depth: 0` fetches all history, which the baseline needs
([actions/checkout][checkout]). `persist-credentials: false` stops the checkout
from leaving the token in the local git configuration. The upload job also
needs `actions: read` on a private repository, and a private or internal
repository needs GitHub Code Security enabled before code scanning results
appear ([uploading a SARIF file][gh-upload]).

### SARIF

**Step 20** has the scan write its results as SARIF, the format code scanning
reads. The `--sarif-output` flag writes the file, and the console output is
discarded. The lab then reads the file back with `jq`:

```sh
semgrep scan --quiet --config appsec.yaml --sarif-output=semgrep.sarif vuln >/dev/null
jq '{version, tool: .runs[0].tool.driver.name, rules: (.runs[0].tool.driver.rules | length), results: (.runs[0].results | length)}' semgrep.sarif
jq -r '.runs[0].results[] | "\(.ruleId) \(.locations[0].physicalLocation.artifactLocation.uri):\(.locations[0].physicalLocation.region.startLine)"' semgrep.sarif
jq -c '.runs[0].tool.driver.rules[] | select(.id == "appsec-sql-injection") | .properties.tags' semgrep.sarif
jq -c '.runs[0].results[0].fingerprints' semgrep.sarif
```

<!-- gate: output -->
```
{
  "version": "2.1.0",
  "tool": "Semgrep OSS",
  "rules": 7,
  "results": 7
}
appsec-path-traversal vuln/export.go:11
appsec-sql-injection vuln/main.go:52
appsec-reflected-xss vuln/main.go:69
appsec-path-traversal vuln/main.go:75
appsec-os-command-injection vuln/main.go:86
appsec-tls-verification-off vuln/main.go:107
appsec-ssrf vuln/main.go:109
["CWE-89","OWASP-A05:2025 Injection","security"]
{"matchBasedId/v1":"requires login"}
```

The file declares version 2.1.0. Code scanning accepts only that SARIF version
([SARIF support][gh-sarif]). The tool is Semgrep OSS, with seven rules and
seven results. The path-traversal rule appears twice in the results, for
`vuln/export.go` and for `vuln/main.go`.

The SQL injection rule carries three tags: `CWE-89`,
`OWASP-A05:2025 Injection` and `security`. GitHub uses `properties.tags` to
filter alerts. It keeps up to 20 tags per rule and shows 10
([SARIF support][gh-sarif]).

The fingerprint line is a placeholder. The SARIF standard defines a
fingerprint as a "stable value that can be used by a result management system
to uniquely identify a result over time" ([SARIF 2.1.0][sarif]). This run had
no Semgrep login, so the value is the text `requires login`, not an
identifier. Do not build a dedup key on it. Code scanning reads only the
`primaryLocationLineHash` from `partialFingerprints`. When a SARIF file has no
such field, the upload action computes it from the source files. That is why
the upload job in the workflow checks out the repository.

Two limits matter for a large scan. A gzip-compressed upload may be at most
10 MB. A run may hold 25,000 results, and GitHub keeps only the top 5,000 by
severity ([SARIF support][gh-sarif]). The upload itself is not run here.

### A suppression that has to explain itself

A suppression is a comment in the code, and it hides a finding from the gate.
Semgrep's `nosemgrep` comment names the rule and sits on the matching line or
the line before it. In Semgrep AppSec Platform, with a login and the inline
comment setting enabled, a suppressed finding is recorded with triage state
Ignored ([ignoring files and code][sg-ignore]). The OSS CLI the lab used prints
nothing for it unless `--disable-nosem` is passed. The lab's policy is stricter
than Semgrep's. A suppression needs a reason and a date that has not passed.

**Step 21** builds `suppress/main.go`, four functions that each return the
same insecure TLS config, each under a different comment. The script writes the
date for `accepted` as 90 days after the run date, in the place shown here as
`DATE-90-DAYS-AHEAD`:

```go
package main

import "crypto/tls"

func accepted() *tls.Config {
	// nosemgrep: appsec-tls-verification-off -- until=DATE-90-DAYS-AHEAD reason=the stand-in serves a self-signed certificate
	return &tls.Config{InsecureSkipVerify: true}
}

func lapsed() *tls.Config {
	// nosemgrep: appsec-tls-verification-off -- until=2020-01-01 reason=left over from an old release
	return &tls.Config{InsecureSkipVerify: true}
}

func unexplained() *tls.Config {
	// nosemgrep: appsec-tls-verification-off
	return &tls.Config{InsecureSkipVerify: true}
}

func wrongID() *tls.Config {
	// nosemgrep: some-other-rule -- until=DATE-90-DAYS-AHEAD reason=names a rule that is not this one
	return &tls.Config{InsecureSkipVerify: true}
}
```

With the comments in place, Semgrep leaves one finding, the one whose comment
names another rule:

```sh
semgrep scan --quiet --json --config appsec.yaml suppress | findings
```

<!-- gate: output -->
```
suppress/main.go:22 appsec-tls-verification-off
```

`--disable-nosem` turns the comments off, and all four come back:

```sh
semgrep scan --quiet --json --disable-nosem --config appsec.yaml suppress | findings | wc -l
```

<!-- gate: output -->
```
4
```

The three findings that the comments hide are the ones the policy has to
check. Semgrep hid `lapsed` and `unexplained` as readily as `accepted`.

**Step 22, deliberate: the suppression check fails.** The lab's
`suppression_check` is a shell function, not a Semgrep command. It reads each
`nosemgrep` comment and fails the ones that break the policy:

```sh
suppression_check() {
  local today bad=0 f n rest until; today=$(date -u +%F)
  while IFS=: read -r f n rest; do
    until=$(printf '%s' "$rest" | grep -o 'until=[0-9-]*' | head -1 | cut -d= -f2)
    if ! printf '%s' "$rest" | grep -q 'reason='; then echo "$f:$n: no reason="; bad=1
    elif [ -z "$until" ]; then echo "$f:$n: no until=DATE"; bad=1
    elif [[ "$until" < "$today" ]]; then echo "$f:$n: lapsed on $until (today is $today)"; bad=1; fi
  done < <(grep -rn 'nosemgrep' "$@" --include='*.go')
  return $bad
}
```

```sh
suppression_check suppress; echo "exit=$?"
```

<!-- gate: output -->
```
suppress/main.go:11: lapsed on 2020-01-01 (today is 2026-12-10)
suppress/main.go:16: no reason=
exit=1
```

Line 11 has a date that has passed. Line 16 has no reason. The runner's clock
read 2026-12-10 when the transcript was recorded, so the check printed that
date, and the output is quoted as it was printed. The `accepted` function
passes, and `wrongID` passes this check too, because the check reads the reason
and the date and not which rule the comment names. Semgrep is what leaves
`wrongID` unsuppressed. The fix for each failing line is either a reason and a
future date, or removing the suppression and fixing the code. Either way the
next run is the record that shows which one happened.

### Bandit on the ML Python

Semgrep is not the only scanner for Python. **Step 23** runs Bandit from the
virtual environment and filters the JSON with `jq`. The first command scans the
serving and training code the guide ships under `ml/`:

```sh
cd ml && ../../venv/bin/bandit -q -r serve train -f json 2>/dev/null | jq -r '.results[] | "\(.filename):\(.line_number) \(.test_id) \(.test_name) \(.issue_severity) CWE-\(.issue_cwe.id)"'; cd ..
```

<!-- gate: output -->
```
serve/predictor.py:222 B104 hardcoded_bind_all_interfaces MEDIUM CWE-605
```

Bandit flags `serve/predictor.py` on line 222 as B104, a hardcoded bind to
all interfaces. It rates the finding MEDIUM and labels it CWE-605. It reports
nothing else in that code, and in particular nothing on line 97, where
`joblib.load` reads the model.

The second command scans a sample file that the script writes, with one call of
each kind: `pickle.load`, `yaml.load`, `subprocess.run` with `shell=True`,
`joblib.load` and `hashlib.md5`:

```sh
cd mlsample && ../../venv/bin/bandit -q -r . -f json 2>/dev/null | jq -r '.results[] | select(.test_id | IN("B301","B506","B602","B324")) | "\(.filename):\(.line_number) \(.test_id) \(.test_name) CWE-\(.issue_cwe.id)"'; cd ..
```

<!-- gate: output -->
```
./sample.py:10 B301 blacklist CWE-502
./sample.py:14 B506 yaml_load CWE-20
./sample.py:18 B602 subprocess_popen_with_shell_equals_true CWE-78
./sample.py:26 B324 hashlib CWE-327
```

B301 is CWE-502, deserialization of untrusted data, which OWASP places under
[A08:2025 Software or Data Integrity Failures][a08]. B602 is CWE-78, the OS
command weakness from step 6. B324 is CWE-327, a weak hash, which OWASP files
under [A04:2025 Cryptographic Failures][a04]. B506 is a `yaml_load` call,
labelled CWE-20.

The `joblib.load` call on line 22 of the sample is not in these results. The
B301 page lists the modules it covers: pickle, dill, shelve, jsonpickle and
`pandas.read_pickle`. It does not list joblib ([Bandit blacklist calls][b301]).
The lab's Bandit run did not flag the call either, so a clean Bandit run does
not vouch for it.

**Step 24** runs the Semgrep rule on the model server:

```sh
semgrep scan --quiet --json --config appsec.yaml ml | findings
```

<!-- gate: output -->
```
ml/serve/predictor.py:97 appsec-ml-joblib-load
```

`appsec-ml-joblib-load` is a rule written for this repository's model server,
and its test is the `appsec.py` file from step 9. The scanner had a blind spot,
and a rule closed it. A scanner's blind spot is a rule you can write.

### Part 2: the SSRF chain on a kind cluster you own

Part 2 runs the SSRF chain against the three images the script built in step 2.
It needs the kind cluster whose context the script checked at the start. The
script refuses to continue on any context that does not start with `kind-`. The
transcript prints the context name as `kind-<cluster>`, because the real name
is the runner's.

**Step 25** checks the context and loads the three images into the cluster. The
images are built from `scratch`, each with a single static binary and
`USER 65532:65532`, so none is a third-party image and none needs a digest:

```sh
kubectl config current-context | sed 's/^kind-.*/kind-<cluster>/'
```

<!-- gate: output -->
```
kind-<cluster>
```

```sh
docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^p18-06-' | sort
```

<!-- gate: output -->
```
p18-06-fixed:lab
p18-06-standin:lab
p18-06-vuln:lab
```

### The namespace and the three Deployments

**Step 26** applies one file. It creates the namespace, labelled `restricted`
for enforce, audit and warn, a ServiceAccount with its token not mounted, and
three Deployments. `fetcher` runs the vulnerable build and is the service the
attacker talks to. `metadata` runs the stand-in as the metadata endpoint, and
`partner` runs the same stand-in as the partner API the fetcher is allowed to
reach. Two Services, `metadata` and `partner`, put each stand-in behind a name.

Every workload carries the baseline from
[Part 05 ch.02](../05-security/02-pod-security.md): a non-root user and group
with the numeric ID the image declares, the `RuntimeDefault` seccomp profile,
no privilege escalation, a read-only root file system with an `emptyDir` on
`/tmp`, all capabilities dropped, and requests with a memory limit. The token
is not mounted on the Pod or on the ServiceAccount, which is what makes the
fetcher's request to the API server arrive with no credential. The fetcher's
`ALLOWED_HOSTS` is `partner`, and the other two Deployments are the stand-in on
different names. No `fsGroup` is set, because no volume needs one.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: p18-06-lab
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: lab
  namespace: p18-06-lab
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fetcher
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: fetcher }
  template:
    metadata:
      labels: { app: fetcher }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-vuln:lab
          args: ["-addr", ":8080"]
          env:
            - name: ALLOWED_HOSTS
              value: partner
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits: { memory: 128Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: metadata
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: metadata }
  template:
    metadata:
      labels: { app: metadata }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-standin:lab
          args: ["-addr", ":8080"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits: { memory: 64Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: partner
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: partner }
  template:
    metadata:
      labels: { app: partner }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-standin:lab
          args: ["-addr", ":8080"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits: { memory: 64Mi }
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
  name: metadata
  namespace: p18-06-lab
spec:
  selector: { app: metadata }
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: partner
  namespace: p18-06-lab
spec:
  selector: { app: partner }
  ports:
    - port: 80
      targetPort: 8080
```

The vulnerable build runs only in `p18-06-lab`. The namespace carries the Pod
Security labels at `restricted`, and the three Deployments are admitted under
them, because none of these Pods asks for more than the baseline. Nothing here
is insecure at the manifest level. The insecure part is the code in the
`p18-06-vuln:lab` image.

```sh
kubectl apply -f ../k8s/lab.yaml
```

<!-- gate: output -->
```
namespace/p18-06-lab created
serviceaccount/lab created
deployment.apps/fetcher created
deployment.apps/metadata created
deployment.apps/partner created
service/metadata created
service/partner created
```

```sh
for d in fetcher metadata partner; do kubectl -n p18-06-lab rollout status deploy/$d --timeout=180s; done
```

<!-- gate: output -->
```
Waiting for deployment "fetcher" rollout to finish: 0 of 1 updated replicas are available...
deployment "fetcher" successfully rolled out
deployment "metadata" successfully rolled out
deployment "partner" successfully rolled out
```

All three rollouts succeed, so the namespace admitted them at `restricted`.
The script then reaches the fetcher with a port-forward, and every request in
this part goes to `127.0.0.1:18083`:

```sh
kubectl -n p18-06-lab port-forward deploy/fetcher 18083:8080
```

### The attack, step by step

**Step 27, deliberate: SSRF to the stand-in for the cloud metadata endpoint.**
The caller sends a URL that names the `metadata` Service. The vulnerable
fetcher requests it and returns what it got.

```sh
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
```

<!-- gate: output -->
```
upstream status 200
{"AccessKeyId":"FAKE-NOT-A-CREDENTIAL","SecretAccessKey":"FAKE-NOT-A-CREDENTIAL"}
```

The stand-in plays the role of 169.254.169.254. On a cloud node, that path
would return the node's credentials. Here it returns a credential that says it
is fake, because kind has no metadata endpoint and the lab did not use a
cloud.

**Step 28, deliberate: SSRF to the kube-apiserver.** The same fetcher is asked
for two URLs on `kubernetes.default.svc`. The first is `/version`, which any
caller may read. The second is the list of secrets in the lab's own namespace.
The `sed 1d` drops the fetcher's first line, `upstream status`, so `jq` reads
the JSON body.

```sh
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version' | sed 1d | jq -r '.gitVersion // "no version in the answer"'
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/api/v1/namespaces/p18-06-lab/secrets' | sed 1d | jq -r '"\(.code) \(.message)"'
```

<!-- gate: output -->
```
v1.37.0
403 secrets is forbidden: User "system:anonymous" cannot list resource "secrets" in API group "" in the namespace "p18-06-lab"
```

The server's certificate is not checked, because the vulnerable build sets
`InsecureSkipVerify`, which is the weakness the `appsec-tls-verification-off`
rule found in step 12. The role that makes `/version` readable names it:

```sh
kubectl get clusterrole system:public-info-viewer -o jsonpath='{.rules[0].nonResourceURLs}{"\n"}'
```

<!-- gate: output -->
```
["/healthz","/livez","/readyz","/version","/version/"]
```

Read the two answers together. The fetcher, with no token, reached the API
server as `system:anonymous`. The API server returned its version, because the
`system:public-info-viewer` ClusterRole grants read on `/version` to
unauthenticated callers ([RBAC reference][rbac]). It refused the secrets list
with a 403. So the attack did not read any secret. RBAC held, and the chain
stops there. The leak is the version, which tells an attacker which release
the cluster runs, and a route from the Pod to the control plane that the
workload never needed. A fetcher with a mounted token would arrive as its own
ServiceAccount, and what it could read would then depend on that account's
RBAC, which this lab did not test.

### The code fix, deployed

**Step 29** deploys the fixed build in place of the vulnerable one, restarts the
port-forward and sends the same two requests, plus one to the partner:

```sh
kubectl -n p18-06-lab set image deploy/fetcher app=p18-06-fixed:lab && kubectl -n p18-06-lab rollout status deploy/fetcher --timeout=180s
```

<!-- gate: output -->
```
deployment.apps/fetcher image updated
Waiting for deployment "fetcher" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "fetcher" rollout to finish: 1 old replicas are pending termination...
deployment "fetcher" successfully rolled out
```

```sh
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://partner/partner/status'
```

<!-- gate: output -->
```
host not allowed
HTTP 403
host not allowed
HTTP 403
upstream status 200
{"partner":"ok"}
HTTP 200
```

The allow-list refuses the stand-in and the API server, and the partner still
answers. That is layer 1 working in the cluster. Layer 2 is on the path to the
partner too, and it did not refuse the partner, because the partner's address
is a cluster Service IP and `refuseInternal` refuses only loopback, link-local
and the unspecified address.

### The network control

**Step 30** goes back to the vulnerable build, so the code is wrong again, and
adds four NetworkPolicies. A default-deny policy covers every Pod in the
namespace for ingress and egress. One policy allows DNS egress to CoreDNS in
`kube-system`. One allows the fetcher to reach the partner on port 8080, and
one allows the partner to accept that traffic. The pattern is taught in
[Part 02 ch.06](../02-networking/06-network-policies.md). Here it is the
control that holds when the code does not.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-06-lab
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: p18-06-lab
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: kube-system }
          podSelector:
            matchLabels: { k8s-app: kube-dns }
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: fetcher-to-partner
  namespace: p18-06-lab
spec:
  podSelector:
    matchLabels: { app: fetcher }
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: { app: partner }
      ports:
        - { protocol: TCP, port: 8080 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: partner-from-fetcher
  namespace: p18-06-lab
spec:
  podSelector:
    matchLabels: { app: partner }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: { app: fetcher }
      ports:
        - { protocol: TCP, port: 8080 }
```

The policies carry no workload, so they have no baseline fields to set. The
script swaps the image back, waits for the rollout, applies the file, and
restarts the port-forward and waits 8 seconds. The port-forward kept working
under default deny in this run, so the lab can still reach the fetcher. Read
no more into that than the observation.

```sh
kubectl -n p18-06-lab set image deploy/fetcher app=p18-06-vuln:lab && kubectl -n p18-06-lab rollout status deploy/fetcher --timeout=180s && kubectl apply -f ../k8s/netpol.yaml
```

<!-- gate: output -->
```
deployment.apps/fetcher image updated
Waiting for deployment "fetcher" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "fetcher" rollout to finish: 1 old replicas are pending termination...
Waiting for deployment "fetcher" rollout to finish: 1 old replicas are pending termination...
deployment "fetcher" successfully rolled out
networkpolicy.networking.k8s.io/default-deny created
networkpolicy.networking.k8s.io/allow-dns created
networkpolicy.networking.k8s.io/fetcher-to-partner created
networkpolicy.networking.k8s.io/partner-from-fetcher created
```

The same three requests then go to the vulnerable build. This is a deliberate
step, because the vulnerable build is running, but this time the network
decides:

```sh
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version'
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://partner/partner/status'
```

<!-- gate: output -->
```
upstream error: Get "http://metadata/latest/meta-data/iam/security-credentials/lab-role": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
upstream error: Get "https://kubernetes.default.svc/version": context deadline exceeded (Client.Timeout exceeded while awaiting headers)
upstream status 200
{"partner":"ok"}
```

The vulnerable code is still in the build. The two internal requests did not
complete, and the fetcher's own 5-second client timeout ended them. The
allowed partner still answers. Each layer stops a different path: the
allow-list by name, the address check by destination, and the network by route.
This run did not combine the layers: step 29 ran layer 1 without the policy,
and step 30 ran the policy without layers 1 and 2.

### Clean up

**Step 31** removes what the run created. The script also removes the three
images and the temporary directory when it exits.

```sh
kubectl delete ns p18-06-lab --ignore-not-found --wait=false
```

<!-- gate: output -->
```
namespace "p18-06-lab" deleted
```

## Cited, not run

The lab did not run the items below. Each one names the source that the
chapter relies on instead.

- **Uploading the SARIF with `github/codeql-action/upload-sarif`.** A private
  repository needs GitHub Code Security for code scanning. The lab wrote the
  file and read it back. The workflow in
  [The gate](#the-gate-a-baseline-and-a-pull-request) is a snippet. See
  [uploading a SARIF file][gh-upload] and [SARIF support][gh-sarif].
- **A pull request workflow that runs Semgrep with `fetch-depth: 0` on
  GitHub.** Shown as a snippet and not run. See the [checkout action][checkout].
- **XXE against a parser that resolves entities.** The lab shows only that
  Go's `encoding/xml` refuses the entity. Libxml2 and Java parsers are the
  cases to test. See the [XXE Prevention Cheat Sheet][xxe-cs].
- **The Ignored triage state in Semgrep AppSec Platform.** The lab used the
  OSS CLI with no login, so no suppressed finding was recorded anywhere. See
  the [ignoring files and code docs][sg-ignore].
- **`--severity` as a gate filter, and `.semgrepignore` or `paths`.** The lab
  ran neither. See the [CLI reference][sg-cli] and the ignore docs.
- **The 07.03 fixture scanned with `appsec.yaml`.** It was not scanned. This
  chapter's own service replaces it, because the fixture has no XSS, path,
  SSRF or TLS routes. See the [fixture][fixture].
- **Semgrep Pro cross-function and cross-file taint** (`interfile: true`). The
  lab used Semgrep OSS. See the [Pro engine introduction][semgrep-pro].
- **The real cloud metadata endpoint, IMDSv1 and IMDSv2.** kind has none, so
  the lab used a stand-in Service. See the
  [SSRF Prevention Cheat Sheet][ssrf-cs] and [Part 10 ch.03][cloudid].
- **DNS rebinding with a name that changes its answer.** Only the loopback
  refusal of the resolved-address check ran (step 15). See the
  [SSRF Prevention Cheat Sheet][ssrf-cs].
- **SonarQube quality gates and Snyk Code.** Documentation only. See the
  [quality gates introduction][sonar-gate] and the [Snyk Code docs][snyk].
- **IAST.** Sensors in the application, only while it runs. See the
  [OWASP DevSecOps guideline page][iast].
- **The symlink case of `os.Root`.** The lab shows `..` and not a symlink. See
  the [Go 1.24 release notes][go124].
- **The `anonymous` field of an AuthenticationConfiguration**, as a way to
  narrow what anonymous callers may read. Not set in the lab. See the
  [authentication reference][authn].
- **gosec and CodeQL on this service.** The lab ran Semgrep and Bandit. The
  gosec rule numbers come from its source at v2.30.0
  ([gosec issue map][gosec-map]), and [Part 07 ch.03][cicd] runs gosec and
  CodeQL on its own fixture.

## Secure code review checklist

A scanner sees the patterns its rules name. A review reads the diff for the
places where a request value, a path or an error leaves the code. Work
through this list on every change that touches a handler, a query, a
template or an outbound call. Each item names what to look for in the diff
and what a tool in this chapter already covers, so the reviewer spends the
time on what is left. [Part 05 ch.09][platform] has the review that every new
service passes. This list is the application-code part of it.
For the correctness side of a review, see
[chapter 20.06](../20-services-behind-the-platform/06-changing-and-reviewing-code-you-did-not-write.md#reviewing-a-change-by-evidence).

- [ ] **Where each request value goes.** Look for a value from the query
  string, a form, a header or a JSON body that reaches a query, a file path,
  a URL, a shell or a response. The taint rules in the lab, such as
  `appsec-sql-injection` and `appsec-os-command-injection`, follow these
  paths. gosec maps its taint rules to CWE-89 (G701), CWE-78 (G702),
  CWE-22 (G703), CWE-918 (G704), CWE-79 (G705) and CWE-117 (G706).
- [ ] **Queries built by joining strings.** Look for `+`, `fmt.Sprintf` or a
  string builder that puts a request value into SQL text. The secure form is
  a placeholder query, shown in the Quick Reference. gosec rules G201 and
  G202 map to CWE-89, and `appsec-sql-injection` reports the same pattern.
- [ ] **Responses written with Fprintf instead of a template.** Look for
  `fmt.Fprintf(w, ...)` or `io.WriteString` that writes request data into
  HTML. The secure form is `html/template`, which escapes by context. The
  lab's `appsec-reflected-xss` rule and gosec G705 (CWE-79) cover the flow.
- [ ] **A path or URL from the caller.** Look for `os.Open`, `filepath.Join`
  or an outbound request built from input. Check that the value passes an
  allow-list, that the file is opened through an `os.Root` from
  `os.OpenRoot`, or that the host is on a host list checked before the
  request is made. gosec G304 (CWE-22) and G703 cover the file path, and G704
  (CWE-918) covers SSRF. A rule clears a flow only through a sanitizer it
  names, so review what the sanitizer checks, not only that one exists.
- [ ] **Exec reaching a shell.** Look for `sh`, `bash` or `-c` in an exec
  call, or a command string that includes caller input. The secure form
  passes arguments as an argument list with no shell. gosec G204 (CWE-78)
  and G702 cover it, and so does `appsec-os-command-injection`.
- [ ] **Errors returned verbatim (CWE-209).** Look for `err.Error()`, or a
  wrapped error, written to the response body. The lab's vulnerable `/books`
  route does it. No rule in this chapter's set covers it, so the reviewer
  decides what the caller may see. OWASP A10, Mishandling of Exceptional
  Conditions, maps CWE-209.
- [ ] **Certificate checks.** Look for `InsecureSkipVerify: true` in a TLS
  config. The lab's `appsec-tls-verification-off` rule found this on the
  vulnerable service, and gosec G402 maps to CWE-295. OWASP A07,
  Authentication Failures, includes CWE-295.
- [ ] **A new nosemgrep without a reason and a date.** Look for the comment in
  the diff. Semgrep honours the comment without checking either field. The
  lab's suppression check fails when the reason is empty or the date has
  passed, so the check has to run in the pipeline to matter.
- [ ] **A new dependency.** Look at the `go.mod` diff. Check the package, who
  maintains it and whether an advisory names it. The dependency scan taught
  in [07.03][cicd] reads the same file on every change, so the reviewer checks
  the choice and the scan checks the version.
- [ ] **Authorization changes.** Look for a route that moved, a role check that
  was removed or widened, or a handler that now reads an object without an
  owner check. No scanner in this chapter checks this. The authorization
  controls come in [18.07](07-api-security-and-dast.md), and until then a human
  reads every change to them.

A human must still review:

- what each allow-list contains, and why each host or path is on it;
- whether an error or a log line shows the caller something they should not
  see;
- every new suppression: its reason, its date, and whether the rule it hides
  was the right rule to silence;
- any change to who may call what, which no scanner in this chapter reads;
- the choice of a new dependency, before its version is scanned.

Automate the rest:

- the taint rules, each with `ruleid` and `ok` lines, run by
  `semgrep --test` on every change to a rule;
- a scan with `--error` and `--baseline-commit`, so that only new findings
  fail the build;
- the suppression check, which fails on an empty reason or a lapsed date;
- gosec and the dependency scan on every change;
- SARIF output, so the same findings reach the platform's code scanning view.

## Build versus buy

The gate in this chapter is small: a Semgrep scan, a baseline commit and a
suppression check, all run from the repository. Commercial products offer the
same idea as a built-in gate, so it helps to know what bar they set. Neither
product was run for this chapter.

SonarQube Server's built-in gate, Sonar way, is the baseline-gate idea written
as thresholds. On new code it requires no new issues, every new Security
Hotspot reviewed, new-code coverage of at least 80.0% and new-code
duplication of at most 3.0%. The coverage and duplication limits are quality
checks, not security checks, so a team that copies the gate copies them too.
See the [quality gate introduction][sonar-gate].

Snyk Code calls itself "a developer-first static application security testing
(SAST) solution". Its semantic engine follows data from source to sink, and it
runs in the IDE, as a pull request check and from the CLI in CI and CD. See
the [Snyk Code documentation][snyk].

Semgrep and CodeQL are the guide's choice because their rules are local files,
and a scan needs no account. This chapter did not compare price, edition limits
or language support, so it makes no claim on them.

Questions to put to a vendor before buying:

- Does the gate fail on new findings only, or on the whole repository? Can the
  baseline be a commit that we name?
- Does it export SARIF 2.1.0, and do the results carry a fingerprint that
  stays the same when code moves?
- Can we write our own rules, with our own sources and sinks, and test them
  in CI the way the lab tests its rule file?

## How it works under the hood

### Taint mode

A taint rule names three things: sources, where caller data enters; sinks,
where a value must not arrive unchecked; and sanitizers, the checks that
clear a value. Semgrep marks the value at a source, carries the mark onward,
stops at a sanitizer and reports at a sink. In the lab the mark survived two
assignments and a `+` on the way to the SQL call, and a call to
`filepath.Join` on the way to the file read.

The community engine analyzes one function at a time. A flow that crosses
functions needs the Pro engine, and the rule has to set `interfile: true`
under its `options`. Check which engine a rule needs before you trust its
silence.

This is why the older rule missed the SQL injection. The Bookstore rule from
07.03 matches a query joined inside the call, as in `db.Query(a + b)`. The
vulnerable route joins the string first and calls `db.Query(query)`, so the
call has no `+` in it. On the vulnerable service the older rules reported one
finding, the shell line. The taint rules reported six findings on the same
service, the shell line among them, so the SQL injection was one of the five
that the older rules did not report.

The sanitizer works the same way in reverse. The SSRF rule, run with the
sanitizer removed from it, reported the fetch on the fixed service. With the
sanitizer in place, the fixed service was not reported. The rule is only as
good as the sanitizers it names, and it checks that the call happened, not
that the check inside it is sound.

### Baseline

`--baseline-commit` tells Semgrep to show only results that the named commit
does not already have, so the directory has to be a git repository that
contains the commit. The CLI reference says Semgrep aborts when the directory
is not a repository, when it has unstaged changes, or when the commit does not
exist.

In the lab, the legacy commit held the findings that were already in the code.
A later commit added a route with a path traversal in it. The full scan of the
tree reported seven findings. The gate with `--baseline-commit legacy` printed
one of them, `vuln/export.go:11`, and exited 1. The six older findings were
accepted and did not fail the build.

### SARIF

Each SARIF result carries a `ruleId`, a location with a file and a line, and a
`fingerprints` object. The lab's SARIF file reports version 2.1.0 and the
tool name Semgrep OSS. Its rule for SQL injection carries the tags `CWE-89`,
`OWASP-A05:2025 Injection` and `security`, which is how a platform can filter
by CWE or by OWASP category.

The fingerprint is what turns a result into an alert over time. The SARIF
specification calls it a "stable value that can be used by a result management
system to uniquely identify a result over time". GitHub code scanning reads
`primaryLocationLineHash` from `partialFingerprints`. If that field is missing,
the upload action computes it from the source files. The lab's file puts a
value under a different key, `matchBasedId/v1`, so check which key your
platform reads before you rely on it. See the [SARIF 2.1.0 specification][sarif]
and [GitHub's SARIF support notes][gh-sarif].

### Dialer.Control

A host allow-list checks the name in the URL. A name can resolve to any
address, so the check on the name is not enough. The second layer in the lab
checks the address the connection will use, in the dialer's `Control`
function. The Go documentation says `Control` is called after the network
connection is created and before the dial ([net.Dialer][dialer]). The lab
shows that the function sees an IP and not the name. It refuses anything that
is not an IP, and the request to the name `partner` in step 29 was not refused.

In the lab, the request for an address on loopback did not get the host
check's 403. It got HTTP 502 with `upstream error`, so the host check passed
and the connection was refused later. That second refusal is the layer that
would stop DNS rebinding: a name on the list that later resolves to
`127.0.0.1` or to a link-local address. The lab ran the loopback case and no
name that changes its answer. The check as written refuses loopback,
link-local and unspecified addresses only, so a private address such as a
cluster Service IP passes it and is left to the allow-list and the
NetworkPolicy. OWASP's SSRF cheat sheet says that allow-listing domains alone
does not stop DNS rebinding, and that the resolved address has to be checked.

## Production notes

> **In production:** A shallow clone breaks the baseline. `actions/checkout`
> fetches one commit by default, and `--baseline-commit` needs the commit it
> names to exist in the clone. Set `fetch-depth: 0` on the checkout that runs
> the scan. Keep `persist-credentials: false`, so the token is not left in the
> local git config. Treat a scan that exits 2 as a failed gate, so a missing
> history cannot quietly pass.

> **In production:** Run Semgrep from a pinned digest. The image
> `semgrep/semgrep:1.189.0` has the index digest
> `sha256:2408c330d17e5454690bb878ecbe48161ca20dca131c763128f0dc4b01e27d40`.
> The repository's `ci/scan.sh` pins 1.180.0 by its own digest. Bump the pin
> by reading the new digest from the registry, and review the bump like any
> other dependency, because a new engine version can change what a rule
> reports.

> **In production:** Treat every suppression as a review item. A `nosemgrep`
> comment hides a finding from the scan. Only Semgrep AppSec Platform, with a
> login, records it with triage state Ignored. The OSS CLI keeps no record, so
> the comment itself is the record. A reviewer checks the reason, the date and
> whether the rule was the right one to silence. The suppression check in the
> pipeline checks the first two.

> **In production:** `/version` answers anonymous callers. The
> `system:public-info-viewer` ClusterRole grants read access to `/version` and
> other non-sensitive paths, and it is bound to `system:unauthenticated`. Anyone
> who can reach the API server can read the version, and so learn which
> release the cluster runs. Keep this in the threat model. On a cluster where
> you set the flags, `--anonymous-auth=false` turns anonymous access off, but
> check what depends on it first, and the lab did not test it. See the
> [RBAC reference][rbac] and the [authentication reference][authn].

> **In production:** The vulnerable image runs in one place, a lab namespace.
> The lab's fetcher is built from code that fails on purpose. It runs only in a
> namespace that the lab creates, labels and owns, and never in `bookstore` or
> `default`. The run deletes its namespace at the end. Do not copy the
> vulnerable image into a shared cluster to "test" a policy.

> **In production:** Cloud identity is not in this chapter. The metadata
> endpoint in the lab stands in for a cloud one. The controls that answer a
> real metadata request, IMDSv2 on AWS and Workload Identity, belong to
> [10.03][cloudid]. The egress NetworkPolicy in [02.06][netpol] is the network
> layer, and the lab showed it holding when the code was wrong.

## Quick Reference

The forms below are the secure ones. The lab's insecure forms are not shown.

### Placeholder query

A placeholder keeps the request value out of the SQL text. The driver binds it.
Use the placeholder syntax of your driver; `?` is the form the lab's SQLite
driver takes.

```go
rows, err := db.Query("SELECT title FROM books WHERE lang = ?", lang)
```

### html/template

`html/template` escapes the value for the context it lands in.

```go
var page = template.Must(template.New("hello").Parse("<h1>hello {{.}}</h1>\n"))

// in the handler:
page.Execute(w, r.URL.Query().Get("name"))
```

### os.OpenRoot

Go 1.24 added `os.OpenRoot`. Its methods do not open paths that lead outside
the directory, including symbolic links that point out of it. See the
[Go 1.24 release notes][go124].

```go
root, err := os.OpenRoot(*docs)
f, err := root.Open(r.URL.Query().Get("name"))
```

### exec without a shell

The arguments go to the program as a list. No shell reads them. Check the
value against an allow-list pattern first.

```go
if !hostRe.MatchString(host) {
	http.Error(w, "bad host", http.StatusBadRequest)
	return
}
out, _ := exec.Command("echo", "checking", host).CombinedOutput()
```

### The allow-list sanitizer

Check the URL against a fixed list of hosts before it is fetched. The Semgrep
rule names this function as the sanitizer.

```go
func allowedURL(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || !allowed[u.Hostname()] {
		return nil, errBlock
	}
	return u, nil
}
```

### Rule tests

Each rule has a test file. A `ruleid:` line expects a finding on the next line,
and an `ok:` line expects none. The suite runs with:

```sh
semgrep --test --config . tests 2>&1 | tail -3
```

### The gate with a baseline

The gate fails only on findings that the baseline commit does not have. In CI
the baseline is the commit your main branch was at before the change. The lab
used `legacy` for the failing run and `HEAD` for the passing one.

```sh
semgrep scan --quiet --error --baseline-commit legacy --config appsec.yaml vuln fixed
```

### A scan that fails on findings

Without `--error`, a scan with findings exits 0.

```sh
semgrep scan --quiet --error --config appsec.yaml fixed; echo "exit=$?"
```

### A suppression with a reason and a date

The comment sits on the line of the match or on the line before it. The lab's
suppression check reads the `until=` date and the `reason=` field, and fails
when either is missing or the date has passed. Fill in both fields for each
suppression.

```go
// nosemgrep: <rule-id> -- until=YYYY-MM-DD reason=<why this is safe>
```

Copy `<rule-id>` from the `check_id` field in the JSON output. It carries a path
prefix when the rule file is not in the working directory, and a bare id then
does not suppress.

### A default-deny NetworkPolicy with DNS

Apply this in a new namespace, before the workloads, then add the explicit
allows from [02.06][netpol]. Applied to a namespace that already serves
traffic, a default-deny with only a DNS allow cuts that traffic. The lab's set
of policies included an `allow-dns` policy next to `default-deny`, so that names
still resolve. `my-app` is a placeholder namespace.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: my-app
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: my-app
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: kube-system }
          podSelector:
            matchLabels: { k8s-app: kube-dns }
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
```

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise;
> the answer is the check.

1. **The Bookstore rule from 07.03 found one finding on the vulnerable service.
   The taint rule found the SQL injection that it missed. Why?**
    <details><summary>Show answer</summary>

    The older rule matches a query that is joined inside the call, as in
    `db.Query(a + b)`. The vulnerable route builds the query in a variable
    first and calls `db.Query(query)`, so the call has no `+` and the rule does
    not match. The taint rule marks the request value at its source and follows
    it through the assignments to the sink, so the shape of the call does not
    matter. It reported six findings on the vulnerable service, against one
    for the older rules.

    </details>

2. **The rule tests said `5/6: 1 unit tests did not pass` after the `ruleid`
   annotation on the SQL line was changed to `ok`. What does an `ok`
   annotation protect against, and what does the failure say?**
    <details><summary>Show answer</summary>

    An `ok` line protects against a rule that fires on code the author
    says is safe, which is a false positive. Here the annotation was put on
    a line that is vulnerable, so the rule fired where the test said it
    should not, and the test failed. The failure says the rule still finds the
    flaw, and it is the annotation that is wrong. The other five tests had
    their annotations right, so five of six passed. The run exited 1, so a
    wrong annotation stops the change instead of passing silently.

    </details>

3. **The baseline gate printed one finding although the tree has seven. What
   does that tell you, and what does a shallow clone do to the gate?**
    <details><summary>Show answer</summary>

    Six of the seven findings were already in the baseline commit, so the gate
    accepted them and failed only on the route the change added. A shallow
    clone may not hold the baseline commit. The CLI reference says Semgrep
    aborts when the hash does not exist, so the gate stops, and a stopped
    gate must count as a failure and not as a pass. Set `fetch-depth: 0`.

    </details>

4. **A `nosemgrep` comment has no reason. What stops the merge, and what does
   Semgrep do with the comment itself?**
    <details><summary>Show answer</summary>

    The suppression check stops the merge. On the lab's file it printed
    `no reason=` for the line and exited 1. Semgrep does not check the reason.
    It honours the comment and hides the finding; with `--disable-nosem` the
    same file gave 4 findings where the default run gave 1. The OSS CLI prints
    nothing for the suppressed finding. The record exists only if you keep the
    suppression comments, which the check reads, or use Semgrep AppSec Platform,
    which marks the finding Ignored.

    </details>

5. **The SSRF request to `https://kubernetes.default.svc/version` succeeded and
   the one to `/secrets` returned 403. What does each tell you, and what do
   you change in the cluster and in the code?**
    <details><summary>Show answer</summary>

    `/version` answered because `system:public-info-viewer` grants it to
    unauthenticated callers, and the fetcher had no token, so its request
    reached the API server as `system:anonymous`. The 403 on the secrets shows
    that authorization refused the anonymous read, so no secret was disclosed.
    The request still left the pod, so the refusal is a backstop, not the fix.
    In the cluster, the default-deny egress policy stopped the fetcher reaching
    `kubernetes.default.svc`, and the lab's request timed out. In the code, the
    host allow-list refused the same URL with 403 `host not allowed`. Turning
    anonymous access off with `--anonymous-auth=false` is a cluster-wide
    change that the lab did not test.

    </details>

6. **A listed host resolved to loopback. Which layer refused it, and what attack
   is that layer for?**
    <details><summary>Show answer</summary>

    The second layer. The request got past the host check, since the answer was
    HTTP 502 with `upstream error` and not the 403 `host not allowed`. The
    refusal came when the dialer checked the address after resolution. The
    attack is DNS rebinding: a name the host check allows, which later resolves
    to an internal address. Checking the name alone cannot stop it. The lab ran
    only the loopback case, and the check refuses loopback, link-local and
    unspecified addresses, so say which addresses your own check must refuse.

    </details>

7. **Bandit reported nothing about `joblib.load`. What do you do?**
    <details><summary>Show answer</summary>

    Do not read the silence as a pass. Bandit's B301 covers pickle and the
    modules that wrap it, and its documentation does not mention joblib. Write
    a Semgrep rule for `joblib.load`, with `ruleid` and `ok` tests, and run it on
    the model server. The lab's rule found the call at
    `ml/serve/predictor.py:97`. The weakness is CWE-502, under OWASP A08.
    Check the origin of the model artifact before it is loaded, as
    [Part 12 ch.06][mlserve] does. Then put the rule in the pipeline, so the
    next change is checked too.

    </details>

## Further reading

- [OWASP Top 10:2025][top10], the categories the rules and the review map to.
- OWASP cheat sheets: [SQL injection prevention][sqli-cs],
  [server-side request forgery prevention][ssrf-cs] and
  [XML external entity prevention][xxe-cs]. The XXE sheet does not cover Go,
  so read it for the principle.
- Semgrep: [testing rules][sg-test], the [CLI reference][sg-cli], and
  [ignoring files and findings][sg-ignore].
- [SARIF 2.1.0][sarif] and [GitHub's SARIF support][gh-sarif].
- The [Go 1.24 release notes][go124], for `os.OpenRoot`.
- [html/template][htmltpl], for contextual escaping.

[fixture]: ../examples/bookstore/ci/fixtures/vulnerable/main.go
[cicd]: ../07-delivery/03-cicd-pipeline.md
[netpol]: ../02-networking/06-network-policies.md
[cloudid]: ../10-cloud-and-managed-kubernetes/03-cloud-identity.md
[mlserve]: ../12-kubernetes-for-machine-learning/06-model-serving-and-inference.md
[supply]: ../05-security/03-supply-chain.md
[audit]: ../05-security/08-audit-detection-and-incident-response.md
[platform]: ../05-security/09-running-security-on-a-platform-team.md
[waf]: ../13-grand-capstone-bookstore-platform/07-edge-gateway-waf-rate-limiting.md
[top10]: https://top10.owasp.org/2025
[owasp-intro]: https://top10.owasp.org/2025/0x00_2025-Introduction
[a01]: https://top10.owasp.org/2025/A01_2025-Broken_Access_Control
[a02]: https://top10.owasp.org/2025/A02_2025-Security_Misconfiguration
[a03]: https://top10.owasp.org/2025/A03_2025-Software_Supply_Chain_Failures
[a04]: https://top10.owasp.org/2025/A04_2025-Cryptographic_Failures
[a05]: https://top10.owasp.org/2025/A05_2025-Injection
[a07]: https://top10.owasp.org/2025/A07_2025-Authentication_Failures
[a08]: https://top10.owasp.org/2025/A08_2025-Software_or_Data_Integrity_Failures
[a10]: https://top10.owasp.org/2025/A10_2025-Mishandling_of_Exceptional_Conditions
[cwe89]: https://cwe.mitre.org/data/definitions/89.html
[cwe79]: https://cwe.mitre.org/data/definitions/79.html
[cwe78]: https://cwe.mitre.org/data/definitions/78.html
[cwe22]: https://cwe.mitre.org/data/definitions/22.html
[cwe918]: https://cwe.mitre.org/data/definitions/918.html
[cwe209]: https://cwe.mitre.org/data/definitions/209.html
[sqli-cs]: https://cheatsheetseries.owasp.org/cheatsheets/SQL_Injection_Prevention_Cheat_Sheet.html
[ssrf-cs]: https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html
[xxe-cs]: https://cheatsheetseries.owasp.org/cheatsheets/XML_External_Entity_Prevention_Cheat_Sheet.html
[dast]: https://owasp.github.io/www-project-devsecops-guideline/latest/02b-Dynamic-Application-Security-Testing
[iast]: https://owasp.github.io/www-project-devsecops-guideline/latest/02c-Interactive-Application-Security-Testing
[semgrep-pro]: https://docs.semgrep.dev/semgrep-code/semgrep-pro-engine-intro
[sg-test]: https://docs.semgrep.dev/writing-rules/testing-rules
[sg-cli]: https://docs.semgrep.dev/cli-reference
[sg-ignore]: https://docs.semgrep.dev/ignoring-files-folders-code
[gosec]: https://github.com/securego/gosec
[gosec-map]: https://raw.githubusercontent.com/securego/gosec/v2.30.0/issue/issue.go
[checkout]: https://github.com/actions/checkout
[gh-sarif]: https://docs.github.com/en/code-security/code-scanning/integrating-with-code-scanning/sarif-support-for-code-scanning
[gh-upload]: https://docs.github.com/en/code-security/code-scanning/integrating-with-code-scanning/uploading-a-sarif-file-to-github
[sarif]: https://docs.oasis-open.org/sarif/sarif/v2.1.0/sarif-v2.1.0.html
[rbac]: https://kubernetes.io/docs/reference/access-authn-authz/rbac/
[authn]: https://kubernetes.io/docs/reference/access-authn-authz/authentication/
[go124]: https://go.dev/doc/go1.24
[godl]: https://go.dev/dl/
[htmltpl]: https://pkg.go.dev/html/template
[dialer]: https://pkg.go.dev/net#Dialer
[b301]: https://bandit.readthedocs.io/en/1.9.4/blacklists/blacklist_calls.html
[sonar-gate]: https://docs.sonarsource.com/sonarqube-server/quality-standards-administration/managing-quality-gates/introduction-to-quality-gates
[snyk]: https://docs.snyk.io/scan-with-snyk/snyk-code
[run]: https://github.com/abd-ulbasit/bookstore-kubernetes-guide/actions/runs/48643146245
[sec-suppress]: #a-suppression-that-has-to-explain-itself
[sec-classes]: #vulnerability-classes-and-the-primitive-that-removes-each
