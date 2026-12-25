# 13.07, Edge: Istio Gateway + Coraza WAF + per-tenant rate limiting

> Gateway API at the edge, Coraza WAF (ModSecurity-compatible OWASP CRS),
> per-tenant rate limiting via Envoy's local rate limiter.

**Estimated time:** ~45 min read · half-day hands-on

**Prerequisites:** [Part 02 ch.05](../02-networking/05-gateway-api.md): Gateway API at the north-south edge · [Part 11 ch.04](../11-advanced-production-patterns/04-service-mesh.md): Istio data plane behind the edge · [Part 13 ch.02](02-tenancy-and-crossplane-onboarding.md): tenant identity rate-limits key off

**You'll know after this:**

- author an Istio `Gateway` + `HTTPRoute` set at the edge with TLS termination
- deploy Coraza WAF with the OWASP Core Rule Set and verify it blocks SQLi / XSS
- configure Envoy local rate limiter scoped per tenant via headers/JWT claims
- compare local vs global rate limiting and choose for a traffic profile
- plan staged rollout of WAF rules to avoid false-positives killing traffic
- run local and global rate limiting side by side and read what happens when the
  limiter's Redis is down

<!-- tags: bookstore-v2, security, networking, istio, coraza, multi-tenancy, envoy-gateway, rate-limiting -->

## Why this exists

The v1 Bookstore runs behind an Ingress controller, Traefik, which
[Part 02 ch.04](../02-networking/04-ingress.md) installs in place of
ingress-nginx. ingress-nginx is
[retired upstream](https://github.com/kubernetes/ingress-nginx): its
repository was archived in March 2026. An Ingress controller is the right
shape for the v1 lesson (Part 02 ch.04 Ingress; Part 09's end-to-end capstone
wiring). It is the **wrong shape for real e-commerce** in three specific ways:

1. **No WAF.** A vanilla Ingress passes whatever the attacker sends.
   Common attacks: SQL injection (`?q=1' OR '1'='1`), XSS
   (`?q=<script>alert(1)</script>`), command injection (`?id=$(rm -rf /)`),
   path traversal (`/static/../../../etc/passwd`): all reach the
   application unfiltered. Real e-commerce platforms run a Web
   Application Firewall (WAF) at the edge.
2. **No rate limiting.** A bot scraping the catalog at 10,000 req/s
   consumes pod resources meant for paying customers; a leaked API
   token is the difference between "we lost a thousand dollars" and
   "we lost a million" depending on whether per-tenant limits kick in.
3. **No bot detection.** A botnet hammering `/api/orders` from 10,000
   distinct IPs is functionally identical to a real flash sale unless
   the edge can tell them apart. Real edges do CAPTCHA challenges +
   IP reputation scoring at the WAF layer.

v2 fixes the first two (WAF + rate limit). Bot detection (the third)
is sketched in Production notes; the production answer is usually a
managed bot-detection vendor (Cloudflare, Akamai, hCaptcha) rather
than a self-hosted stack.

The chapter ships:

- **Gateway API** at the entry: the standardised replacement for
  Ingress, GA since Gateway API v1.0 (October 2023); it ships as CRDs
  you install separately, not tied to a Kubernetes minor. Replaces the
  controller-specific Ingress annotations with a typed `Gateway` +
  `HTTPRoute` resource pair.
- **Coraza**: the Go-native ModSecurity-compatible WAF, loaded as an
  Envoy WASM filter (an Istio `WasmPlugin`) on the gateway. Runs OWASP
  Core Rule Set v4 (sql-injection, xss, command-injection, path-traversal,
  file-upload, http-protocol-violation rules).
- **Envoy local rate limiter**: in-process token bucket per Envoy process,
  keyed per-tenant on the verified JWT claim, which ch.13.04 copies to a
  header.

> **In production:** Teams put WAF behind their CDN's WAF (Cloudflare,
> AWS WAF, Akamai), not behind a self-hosted stack. That is the right
> call when the CDN's WAF is acceptable; the v2 platform ships the
> self-hosted variant because (a) some platforms are CDN-less by
> regulatory regime, (b) the OWASP CRS rules + Coraza shape is the
> same whether you run it self-hosted or buy it; the teaching
> artifact is the rule set.

## Mental model

**The edge does three jobs: terminate-TLS-and-route, defend (WAF +
rate limit + bot), authenticate (Part 13.04). v2 wires all three at
the Istio gateway; the request passes through five filters before
the application sees it.**

- **Gateway API at the edge: the v2 standard.** Three primitives:
  - `GatewayClass`: which controller implements `Gateway` (Istio,
    Envoy Gateway, Contour, Cilium). The platform v2 picks Istio
    because the mesh + the edge are the same Envoy fleet: one set
    of EnvoyFilters covers both layers.
  - `Gateway`: a logical load-balancer. Carries listeners (port +
    protocol + TLS), addresses, and `allowedRoutes`. One per
    cluster usually; per-tenant `Gateway`s are possible but operate
    at higher overhead. Istio provisions a Deployment and a Service
    named `<gateway>-<gatewayclass>` for each one, labelled
    `gateway.networking.k8s.io/gateway-name`; the policies here select
    pods by that label.
  - `HTTPRoute`: how requests reaching the `Gateway` map to
    backend Services. Matches by path, header, method; routes to
    one or more backends with optional weighted split.
  Gateway API is **the** replacement for Ingress: Ingress will
  exist for backwards compatibility but no new features are being
  added. Greenfield uses Gateway API.
- **WAF, Coraza + OWASP CRS as a WASM filter.** Coraza uses the same
  rule format as ModSecurity (`SecRule`) and is maintained upstream. The
  OWASP **Core Rule Set** is the canonical attack-pattern bundle:
  - 920000-929999: protocol enforcement.
  - 930000-933999: local file inclusion + path traversal.
  - 941000-941999: XSS.
  - 942000-942999: SQL injection.
  - 943000-943999: session fixation.
  - 944000-944999: Java-specific attacks.
  Each rule has an anomaly score; the request's total score is
  evaluated against a threshold (default: deny on anomaly >= 5).
  Coraza runs as an Envoy WASM filter: INSIDE the gateway Envoy
  process, no extra Pods, no extra hop.
- **Rate limiting: local in-Envoy, keyed per-tenant via the JWT
  claim.** Two flavours of rate-limiter Envoy supports:
  - **Local**: each Envoy process (each gateway replica) keeps its own
    token bucket; the sum across N replicas is up to N times the limit.
    Fast (no extra hop).
  - **Global**: Envoy calls a separate rate-limit-service (RLS) via
    gRPC; the RLS keeps a Redis-backed exact counter. Slower
    (extra hop per request).
  The platform v2 picks **local** because the per-tenant budget is
  per-edge-replica and the approximation is fine at the e-commerce
  shape. On the Istio edge, this chapter builds only the local variant.
  An exact cluster-wide budget needs a global service, which this chapter
  builds only in
  [step 8](#8-local-against-global-rate-limiting-run-on-envoy-gateway),
  on Envoy Gateway.
- **Filter ordering matters.** The request passes these stages:
  1. TLS termination (the listener does this).
  2. **WAF (Coraza)**: block known-bad payloads. The `WasmPlugin` runs
     in phase `AUTHN`, before the JWT filter.
  3. **JWT authn (RequestAuthentication, `edge/jwt-policies.yaml`)**: verify
     the bearer token and copy its tenant claim to `x-tenant`. It is a copy
     of ch.13.04's policy, selecting the Gateway API pods.
  4. **AuthZ (AuthorizationPolicy, same file)**: require a verified
     principal for `/api/*`.
  5. **Rate limit**: the filter is inserted before the router, which
     places it after the authentication and authorization filters.
  WAF before JWT so an attack payload never reaches the verifier. The
  rate limit comes after authentication, so only verified tenants spend
  a budget. A botnet without a token still reaches the JWT verifier, which
  is the cost of this order.

The trap to keep in view: **WAF is noisy out of the box.** CRS v4
trips on legitimate book titles that contain quotes, on URLs with
plus signs in the query, on POST bodies with HTML in them. The
chapter ships the production tuning loop: start in `DetectionOnly`
mode, watch the audit log, build a whitelist, flip to `On`.

## Threats and controls

| Threat | Control in this chapter | Goes deeper in |
|---|---|---|
| Hostile payloads (SQL injection, XSS, path traversal) reach the app | Coraza WAF, OWASP CRS v4, blocks on anomaly score 5. **Not run:** the chapter's lab did not install Istio, and no block was captured | Steps 5 and 7 here; [Coraza](https://coraza.io/docs/) and [OWASP CRS](https://coreruleset.org/docs/) documentation |
| Abuse volume: one tenant or a bot exhausts shared capacity | Token bucket per tenant on the verified claim; a shared default bucket for the rest. **Not run:** no request was rate limited in a captured run. That holds for the Istio edge. The local and global limiters were run on Envoy Gateway ([step 8](#8-local-against-global-rate-limiting-run-on-envoy-gateway)) | Step 6 here; step 8 here; quotas in 13.02; [Envoy local rate limit](https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/local_rate_limit_filter) |
| Forged tokens at the edge | JWT verification and AuthZ on the Gateway API pods (`edge/jwt-policies.yaml`, a copy of 13.04's policies). **Not run** here | Step 2 here; the issuer is set up in 13.04 |
| The edge CA key: whoever holds it can mint certificates clients trust | The CA is a namespaced Issuer, so only Certificates in `bookstore-platform` can use it. Clients trust only the exported `edge-ca.crt`. Reads of the `edge-ca` Secret remain a limit, enforced with RBAC | Step 2 here; RBAC in [Part 05 ch.01](../05-security/01-authn-authz-rbac.md) |
| Bots that look like buyers (no token, many IPs) | Not built here: a bot-management vendor | Production notes |

## Diagrams

### Diagram A: request flow through the edge (Mermaid)

```mermaid
flowchart LR
    user(["Internet user"])
    cdn["(optional) CDN<br/>Cloudflare / Akamai"]

    subgraph gw["Istio gateway pods<br/>(Envoy fleet)"]
      l1["TLS terminate<br/>(listener)"]
      l2["Coraza WAF<br/>OWASP CRS v4"]
      l3["RequestAuthentication<br/>verify JWT (ch.13.04)"]
      l4["AuthorizationPolicy<br/>require principal for /api/*"]
      l5["rate limit<br/>per-tenant bucket"]
      l6["HTTPRoute<br/>route to Service"]
    end

    svc[("backend service<br/>(catalog / orders / search)")]

    user --> cdn --> l1 --> l2 --> l3 --> l4 --> l5 --> l6 --> svc

    note["WAF 403 = known-bad payload<br/>RA 401 = invalid JWT<br/>AZ 403 = no verified principal<br/>RL 429 = too many for one tenant"]
    l4 -.- note
```

### Diagram B: WAF rules matrix (ASCII)

```text
ATTACK CLASS              SAMPLE PAYLOAD                 CRS RULE   COMMON FP
─────────────────────     ──────────────────────────     ────────   ──────────────────────────
SQL injection             ?q=1' OR '1'='1                942100     book title with quote
SQL injection (union)     ?q=1 UNION SELECT 1            942101     query containing "union"
XSS (script tag)          ?q=<script>alert(1)</script>   941100     embedded HTML preview
XSS (event handler)       <img onload=alert(1)>          941160     legitimate img tag
Command injection         ?id=$(rm -rf /)                932100     shell-like search term
Path traversal            /static/../../../etc/passwd    930100     legitimate ../ in PATH_INFO
Local file inclusion      ?file=../../etc/passwd         930120     same as above
HTTP smuggling            Transfer-Encoding: chunked     921110     none — block
Bad user-agent            User-Agent: sqlmap             913100     none — block
```

### Diagram C: local vs global rate-limit (ASCII)

```text
DIMENSION              LOCAL RATE LIMITER           GLOBAL RATE LIMITER (RLS)
─────────────────────  ───────────────────────────  ────────────────────────────
Where                  in the Envoy process         external gRPC service
Accuracy               N x limit, per replica       exact (Redis-backed)
Latency cost           in-process, no extra hop     one extra hop per request
Operational            zero extra component         RLS Deployment + Redis
Per-tenant key         x-tenant from verified claim same
When it wins           per-gateway-replica fine     need exact cluster-wide budget
```

## Hands-on with the Bookstore Platform

Assumes ch.13.04 ran (Istio installed); ch.13.05 and
13.06 are useful but not strictly required to run this chapter. The
output shown in steps 1 to 7 is illustrative, not captured: this
chapter's lab run did not install Istio. Step 8 is captured. It was
recorded later, on Envoy Gateway and not on Istio, by
`examples/security-lab/labs/13-07-global-rl.sh`, and its transcript is
`examples/security-lab/evidence/13-07.txt`. Step 8 does not use the cluster
of steps 1 to 7: it needs a fresh kind cluster, as its "Run it" paragraph
says.

### 1. Install the Gateway API CRDs

```sh
kubectl config use-context kind-bookstore-platform-us-east

# Standard channel (graduated APIs only). v1.6.0 is the bundle istio.io's
# Gateway API task installs; use the one your Istio release documents.
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml

# Verify the CRDs
kubectl get crd | grep gateway.networking.k8s.io
# gatewayclasses.gateway.networking.k8s.io
# gateways.gateway.networking.k8s.io
# httproutes.gateway.networking.k8s.io
# referencegrants.gateway.networking.k8s.io
```

The Istio controller from ch.13.04 reconciles these resources.

### 2. Issue the edge certificate and apply the Gateway

The HTTPS listener needs a certificate that clients can check. cert-manager
signs it with an edge CA that this chapter creates, so no key sits in a
manifest. Label the namespace first, at `restricted`:

```sh
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: cert-manager
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
EOF

helm repo add jetstack https://charts.jetstack.io
helm install cert-manager jetstack/cert-manager --version v1.21.3 \
  --namespace cert-manager --set crds.enabled=true --wait
```

On chart v1.21.3 the defaults already meet `restricted`: the pods run
non-root with the `RuntimeDefault` seccomp profile, and each container
drops all capabilities and has a read-only root filesystem.

```sh
kubectl apply -f examples/bookstore-platform/edge/edge-ca.yaml
kubectl apply -f examples/bookstore-platform/edge/gateway.yaml
kubectl apply -f examples/bookstore-platform/edge/jwt-policies.yaml

kubectl -n bookstore-platform wait --for=condition=Ready certificate/edge-ca --timeout=120s
kubectl -n bookstore-platform wait --for=condition=Ready certificate/bookstore-platform-edge --timeout=120s

# Export the CA once. Every later chapter uses --cacert edge-ca.crt.
kubectl -n bookstore-platform get secret edge-ca -o jsonpath='{.data.ca\.crt}' \
  | base64 -d > edge-ca.crt

kubectl -n bookstore-platform get gateway,httproute
# NAME                                                        CLASS   ADDRESS   PROGRAMMED   AGE
# gateway.gateway.networking.k8s.io/bookstore-platform-edge   istio             True         10s
#
# NAME                                                              HOSTNAMES   AGE
# httproute.gateway.networking.k8s.io/bookstore-platform-public                 10s
# httproute.gateway.networking.k8s.io/bookstore-platform-api                    10s
# httproute.gateway.networking.k8s.io/bookstore-platform-stripe-webhook         10s
# httproute.gateway.networking.k8s.io/bookstore-platform-redirect               10s
```

The `Gateway` has two listeners (HTTPS on 443, HTTP on 80). The HTTP
listener serves only the redirect route. The HTTPS certificate is issued
by the edge CA, and `allowedRoutes` admits only routes in this namespace.

### 3. Apply the Coraza WAF WasmPlugin

```sh
kubectl apply -f examples/bookstore-platform/edge/coraza-wasmplugin.yaml

kubectl -n bookstore-platform get wasmplugin coraza-waf
# NAME         AGE
# coraza-waf   5s

# The gateway pod loads the module at startup
kubectl -n bookstore-platform logs -l gateway.networking.k8s.io/gateway-name=bookstore-platform-edge --tail=20 | grep -i coraza
# ... wasm log: Coraza initialised; CRS rules loaded ...
```

### 4. Apply the per-tenant rate-limit EnvoyFilter

```sh
kubectl apply -f examples/bookstore-platform/edge/rate-limit-envoy-filter.yaml

kubectl -n bookstore-platform get envoyfilter
# NAME                       AGE
# per-tenant-rate-limit      5s
```

### 5. Test the WAF (port-forward; production uses the cloud LB)

```sh
kubectl -n bookstore-platform port-forward svc/bookstore-platform-edge-istio 8443:443 >/dev/null 2>&1 &
sleep 3

# 5a — legitimate request (200)
curl -s --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" https://localhost:8443/static/index.html
# 200

# 5b — SQL injection (403, rule 942100)
curl -s --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" "https://localhost:8443/api/v2/search?q=1%27%20OR%20%271%27%3D%271"
# 403

# 5c — XSS (403, rule 941100)
curl -s --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" "https://localhost:8443/api/v2/search?q=<script>alert(1)</script>"
# 403

# 5d: path traversal (403, rule 930100). --path-as-is keeps the ../ segments;
# without it curl squashes them and the WAF never sees the traversal.
curl -s --path-as-is --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" "https://localhost:8443/static/../../../etc/passwd"
# 403

# 5e — known-bad user-agent (sqlmap; 403, rule 913100)
curl -s --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" -H "User-Agent: sqlmap/1.7" https://localhost:8443/api/v2/search?q=test
# 403
```

Sample WAF audit log entry (from the Coraza filter):

```sh
kubectl -n bookstore-platform logs -l gateway.networking.k8s.io/gateway-name=bookstore-platform-edge --tail=5 | grep -i transaction
# {"transaction":{"id":"...","client_ip":"127.0.0.1","request":{"uri":"/api/v2/search?q=1%27%20OR%20%271%27%3D%271","method":"GET"},
#  "messages":[{"actionset":"deny","data":"Matched Data: \" OR \" found within ARGS:q","rule":{"id":"942100","msg":"SQL Injection Attack Detected via libinjection","severity":2}}]}
```

### 6. Test per-tenant rate limit

```sh
# The token of ch.13.04 step 3. It lasts 900 seconds: run that step again
# if TOKEN is gone or more than 15 minutes old.
JWT="$TOKEN"

# Hammer the API: 105 requests in <10s. The local rate limiter is
# 100 / 10s / tenant; the 101st onward should return 429.
for i in $(seq 1 105); do
  curl -s --cacert edge-ca.crt -o /dev/null -w "%{http_code}\n" \
    -H "Authorization: Bearer $JWT" \
    "https://localhost:8443/api/v2/search?q=test"
done | sort | uniq -c
# 100 200
#   5 429
```

The 429 response carries `Retry-After: 10` and the `x-rate-limit:
per-tenant` header: the client knows when to retry and the operator
sees which budget the request hit.

### 7. Tune CRS: exclude one rule on one path

A real catalog has book titles like *"Don't Make Me Think"*, and the
apostrophe trips rule 942100 on any path that takes text. Tune in this
order, and do not block on the first day:

1. Set `SecRuleEngine DetectionOnly` in `pluginConfig.directives_map.default`
   of `coraza-wasmplugin.yaml`, then apply it. Rules log but do not block.
2. Read the audit log for about two weeks. For each rule that fires on
   legitimate input, add an exclusion.
3. Scope each exclusion to its path. This line removes rule 942100 for the
   catalog routes only, and nothing else:

```text
SecRule REQUEST_URI "@beginsWith /api/v1/" "id:1000001,phase:1,pass,nolog,ctl:ruleRemoveById=942100"
```

4. Set `SecRuleEngine On` again, apply, and confirm the 403 in step 5b
   still returns.

### 8. Local against global rate limiting, run on Envoy Gateway

Steps 1 to 7 are for the Istio edge, and they were not run. This step is the
captured one. It runs both limiters on Envoy Gateway v1.10.1, on a kind
cluster with one node and Kubernetes v1.37.0, and not on the Istio edge.
The Istio wiring stays **not run**: the EnvoyFilter, the Lua filter, and
the `x-tenant` header that the JWT sets. This lab has no JWT, so the client
sets `x-tenant` itself. The install is the one in
[Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md):
the same release, checked against the same pinned SHA-256.

The local limiter here is Envoy's `local_ratelimit` filter, the filter the
EnvoyFilter of step 4 inserts. The global limiter is Envoy's `ratelimit`
filter, which calls a rate limit service. Envoy Gateway runs
envoyproxy/ratelimit as that service, with Redis behind it. The counting
behaviour belongs to those filters, so it should carry over to the Istio
edge. The wiring around them does not carry over, and this lab does not
test any of it.

The limit is 20 requests an hour per tenant, so the counts are easy to read.
A real limit is higher. The script is
`examples/security-lab/labs/13-07-global-rl.sh`. It is tier A (kind). It
was recorded on a GitHub-hosted runner (run 51048948912, 0 checks failed).
The script took about 2 minutes, and the whole runner job, which also makes
the cluster, about 3 minutes. The transcript is
`examples/security-lab/evidence/13-07.txt`. "Lab step N" below means step N
of that transcript, not a step of this chapter. In the script, `k` is
`kubectl` in the app namespace, and `lg` runs the load client in the `lg`
Pod. `$GW` is the gateway Service address, `$R1` and `$R2` are the
addresses of the two replica Pods, and `$PORT` is the port a replica
listens on.

**Run it with its script.** The script runs every step of the lab, and what
follows shows what it runs and prints, so do not paste those blocks as they
stand. Use a fresh kind cluster, not the one from steps 1
to 7: step 1 of this chapter installs the Gateway API CRDs, and the script
refuses to start when any exist. Make the cluster from the
restricted-default configuration of
[00.07](../00-foundations/07-local-cluster-setup.md). The cluster config
mounts a file by a path relative to `full-guide/`, so create the cluster from
there, and run the script from the repository root:

```bash
(cd full-guide && kind create cluster --name bookstore \
  --config examples/security-lab/kind/cluster-restricted-default.yaml)
bash full-guide/examples/security-lab/labs/13-07-global-rl.sh
kind delete cluster --name bookstore
```

The script exits with status 2, before it changes anything, when the kubectl
context does not start with `kind-`, when any Gateway API CRD exists, when
`envoy-gateway-system`, `p13-07-app` or `p13-07-redis` exists, or when the
Docker engine is remote. It needs `docker` with a local engine (the last
step reads `docker stats` for the kind node), `kubectl`, `curl` and
`python3`, and internet access, because it downloads the Envoy Gateway
manifest and the Pods pull their images. It deletes what it installed when
it ends, which is Envoy Gateway, the CRDs that came with it and the two
namespaces, and you delete the kind cluster yourself. It waits for the
next clock hour when fewer than 5 minutes of the current one are left (see
"The hour boundary" below). The recording's
harness builds the cluster with an etcd that skips fsync; that patch is for
disposable clusters only.

The script measured its own footprint at the end (lab step 16). The node
container used 1.046 GiB. The 18 containers inside it had working sets of
about 833 MiB. Memory pressure read 0.00 on all three averages:

<!-- gate: output -->
```text
bookstore-control-plane  memory 1.046GiB / 15.61GiB  cpu 8.20%
# ...
memory.peak of the node container (includes page cache): 2421 MiB
# ...
18 containers, working sets add up to about 833 MiB
# ...
some avg10=0.00 avg60=0.00 avg300=0.00 total=4
full avg10=0.00 avg60=0.00 avg300=0.00 total=4
```

#### Setup

Redis runs first, in a namespace of its own, labelled `restricted` before
anything is created in it (lab step 2). A default-deny ingress policy
applies there, plus one allow rule that admits only the rate limit Pods.
The two policies and the line of the Deployment that sets how Redis runs
are below. The rest of the manifest is the restricted baseline that
[Part 05 ch.02](../05-security/02-pod-security.md) and
[Part 02 ch.06](../02-networking/06-network-policies.md) teach, and the
script holds the whole of it. The Pod runs as the image's own `redis` user
(uid 999, gid 1000), with a read-only root filesystem, dropped
capabilities, the `RuntimeDefault` seccomp profile, no service account
token, and `emptyDir` volumes for `/data` and `/tmp`.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p13-07-redis}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-rate-limit-service, namespace: p13-07-redis}
spec:
  podSelector: {matchLabels: {app: redis}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: envoy-gateway-system}
          podSelector: {matchLabels: {app.kubernetes.io/name: envoy-ratelimit}}
      ports: [{port: 6379}]
```

This is the Deployment's container (image redis 8.12.2-alpine, by digest)
in the script, reduced to its arguments, and it is a fragment, not a
manifest:

```yaml
args: [redis-server, --save, "", --appendonly, "no", --protected-mode, "no"]
```

`--save ""` and `--appendonly no` keep the counters in memory only, which
matters in the last part of this step. `--protected-mode no` is needed
because Redis has no password and clients reach it by Service address. The
NetworkPolicy is therefore the only control on who can talk to it. That is
acceptable in a lab. Production adds a password and TLS, as the production
notes below say.

The rest of the lab is script-only, and the script holds every manifest:
the echo server and the load client (both with the security baseline and
their own default-deny policies), the Gateway with two data-plane replicas,
the route, and the three edits to Envoy Gateway's `install.yaml`. The
`envoy-gateway-system` namespace is labelled `restricted` before the install.
This part of the chapter shows the output and the one object the lesson is
about, the policy.

```sh
kubectl -n p13-07-redis get deploy,svc,networkpolicy
```

The Service line is left out below, because it shows a cluster address:

<!-- gate: output -->
```text
NAME                    READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/redis   1/1     1            1           3s
# ...
NAME                                                       POD-SELECTOR   AGE
networkpolicy.networking.k8s.io/allow-rate-limit-service   app=redis      3s
networkpolicy.networking.k8s.io/default-deny-ingress       <none>         3s
```

```sh
kubectl -n p13-07-redis exec deploy/redis -c redis -- redis-cli ping
```

<!-- gate: output -->
```text
PONG
```

Envoy Gateway is installed with the rate limit backend set to that Redis
(lab step 3). The script edits the controller's `envoy-gateway-config`
ConfigMap, and its `rateLimit` block reads `failClosed: false` and
`timeout: 100ms`. The timeout is how long the proxy waits for the rate limit
service. Envoy Gateway's default is 20 ms, and the script raises it to
100 ms so a slow Redis reply on a busy runner does not make the gateway fail
open by accident.

```sh
kubectl -n envoy-gateway-system get cm envoy-gateway-config -o jsonpath='{.data.envoy-gateway\.yaml}' | sed -n '/rateLimit:/,/timeout:/p'
```

<!-- gate: output -->
```text
rateLimit:
  backend:
    type: Redis
    redis:
      url: redis.p13-07-redis.svc.cluster.local:6379
  failClosed: false
  timeout: 100ms
```

The controller reads that block when it starts, and it creates the rate
limit service then, whether or not any policy uses it. Lab step 3 lists the
Deployment before any `BackendTrafficPolicy` exists, and then lists the
NetworkPolicies of the namespace:

```sh
kubectl get backendtrafficpolicy -A
kubectl -n envoy-gateway-system get deploy -l app.kubernetes.io/name=envoy-ratelimit
kubectl -n envoy-gateway-system get networkpolicy
```

<!-- gate: output -->
```text
No resources found
# ...
NAME              READY   UP-TO-DATE   AVAILABLE   AGE
envoy-ratelimit   1/1     1            1           12s
# ...
No resources found in envoy-gateway-system namespace.
```

The source agrees: in v1.10.1 the infrastructure runner sets up the rate
limit service at start whenever the controller config has a `rateLimit`
block (`internal/infrastructure/runner/runner.go`, cited, not run). The
last line above also matters. The Envoy Gateway namespace has no
NetworkPolicy, because the install manifest has none and the lab adds none.
The lab's policies cover Redis and the app namespace only, so nothing at the
network level limits who can reach the rate limit service. Its gRPC link
with the proxies is documented as mTLS, which the lab did not test. A
production install would add a policy for that namespace.

The app namespace has an echo server, a client, and a Gateway with two
data-plane replicas (lab step 4). Each replica is a Pod:

```sh
kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name=gw --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
envoy-p13-07-app-gw-23d144af-67fff859c8-2v9zx 2/2 Running
envoy-p13-07-app-gw-23d144af-67fff859c8-9wllt 2/2 Running
```

The limit is one `BackendTrafficPolicy` on the route. Its local form, for
the first half of the lab, is:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata: {name: tenant-local, namespace: p13-07-app}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: shop}]
  rateLimit:
    local:
      rules:
        - clientSelectors: [{headers: [{name: x-tenant, type: Distinct}]}]
          limit: {requests: 20, unit: Hour}
```

`Distinct` gives each `x-tenant` value its own bucket. The global form
(lab step 9) is the same object, named `tenant-global`, with `global` in
place of `local`. The rate limit service itself does not wait for a policy:
Envoy Gateway creates it when the controller starts, because the controller
config has a `rateLimit` block (see the lab step 3 listing above). The two
lines below are its image, pinned by digest, and its container's security
context, which is Envoy Gateway's default: no privilege escalation, all
capabilities dropped, a read-only root filesystem, a non-root user and the
`RuntimeDefault` seccomp profile.

<!-- gate: output -->
```text
docker.io/envoyproxy/ratelimit@sha256:0277b070ac7c1856d7bf430cecc413d84d7cb2023443e8560aaa12d30aba6e55
{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"privileged":false,"readOnlyRootFilesystem":true,"runAsGroup":65534,"runAsNonRoot":true,"runAsUser":65534,"seccompProfile":{"type":"RuntimeDefault"}}
```

#### Local: each replica counts for itself

The local limiter keeps its bucket in the Envoy process. A request for
tenant `warmup-local`, once that tenant is over its limit, gets a 429
with the rate limit headers (lab step 5):

```sh
k get backendtrafficpolicy tenant-local -o jsonpath='{.spec.rateLimit}{"\n"}'
lg head $GW:80 warmup-local 429
```

<!-- gate: output -->
```text
{"local":{"rules":[{"clientSelectors":[{"headers":[{"invert":false,"name":"x-tenant","type":"Distinct"}]}],"limit":{"requests":20,"unit":"Hour"}}]}}
# ...
HTTP 429
content-length: 18
content-type: text/plain
retry-after: 180
x-ratelimit-limit: 20
x-ratelimit-remaining: 0
x-ratelimit-reset: 180
```

The 429 carries `retry-after` and `x-ratelimit-limit: 20`. It has no
`x-envoy-ratelimited` header, although the Envoy Gateway local rate limit
page shows one in its example. The lab did not check what `retry-after`
counts down to for the local limiter, so do not read it as the window.

Eighty requests for each of two tenants, through the Service (lab step 6):

```sh
lg count $GW:80 80 acme-books
lg count $GW:80 80 northwind-books
```

<!-- gate: output -->
```text
acme-books: 200=40 429=40  (80 requests, slowest 7 ms)
# ...
northwind-books: 200=40 429=40  (80 requests, slowest 7 ms)
```

Each tenant got twice its limit through, because two replicas each let 20
through. Sent straight to one replica at a time (lab step 7), each replica
keeps its own count:

```sh
lg count $R1:$PORT 30 contoso-books
lg count $R2:$PORT 30 contoso-books
```

<!-- gate: output -->
```text
contoso-books: 200=20 429=10  (30 requests, slowest 7 ms)
# ...
contoso-books: 200=20 429=10  (30 requests, slowest 11 ms)
```

A request with no `x-tenant` header matches no rule, so it is not limited
(lab step 8):

```sh
lg count $GW:80 40 -
```

<!-- gate: output -->
```text
-: 200=40  (40 requests, slowest 7 ms)
```

The bucket belongs to the Envoy process, so N replicas give a tenant up to N
times the limit. The lab tested two replicas, and each tenant got twice its
limit. Both replicas happened to receive at least 20 requests of each
tenant. A tenant with fewer than 20 requests on one replica would get less
than the full 40. Envoy Gateway's local rate limit page says the same: each
replica allows the full rate. Envoy's `local_ratelimit` filter applies its
limits per Envoy process by default, and the workers of that process share
the bucket. A request with no tenant is not limited at all. A rule with no
`clientSelectors` would apply to all traffic of the route (cited below, not
run).

Two more limits of the local limiter, both from Envoy Gateway's local rate
limit page (cited, not run). With a `Distinct` selector, the buckets of one
rule sit in a least recently used cache of 10,000 entries, and a tenant
evicted from it comes back with a full bucket. Every bucket also starts full
again when a proxy restarts, so a rollout or a scale-up hands every tenant a
fresh bucket on the new replicas. A local bucket is a token bucket that
refills the limit once per fill interval (the translator source, cited, not
run), where the global count above is a fixed window aligned to the clock.
The lab did not look at when a local bucket refills, so do not assume the
two renew at the same moment.

#### Global: one count for both replicas

The global limit uses the same rule. The rate limit service and its Redis
keep one count for the route, and both replicas ask it (lab step 9). The
rate limit service runs in `envoy-gateway-system`:

```sh
k get backendtrafficpolicy tenant-global -o jsonpath='{.spec.rateLimit}{"\n"}'
kubectl -n envoy-gateway-system get deploy,pods -l app.kubernetes.io/name=envoy-ratelimit --no-headers | awk '{print $1, $2, $3}'
```

<!-- gate: output -->
```text
{"global":{"rules":[{"clientSelectors":[{"headers":[{"invert":false,"name":"x-tenant","type":"Distinct"}]}],"limit":{"requests":20,"unit":"Hour"}}]}}
# ...
deployment.apps/envoy-ratelimit 1/1 1
pod/envoy-ratelimit-64ccb4cc58-v9wkr 1/1 Running
```

Eighty requests per tenant, through the Service (lab step 10). The first 20
pass, whichever replica they reach, and the rest get 429:

```sh
lg count $GW:80 80 acme-books
lg count $GW:80 80 northwind-books
```

<!-- gate: output -->
```text
acme-books: 200=20 429=60  (80 requests, slowest 8 ms)
# ...
northwind-books: 200=20 429=60  (80 requests, slowest 8 ms)
```

The 429 has `retry-after`, the seconds left in the window. The
`x-ratelimit-limit` header carries the limit and its window in seconds:

```sh
lg head $GW:80 acme-books
```

<!-- gate: output -->
```text
HTTP 429
content-length: 0
retry-after: 628
x-ratelimit-limit: 20, 20;w=3600
x-ratelimit-remaining: 0
x-ratelimit-reset: 628
```

Then 30 requests to each replica, one replica after the other (lab step 11).
The second replica passes none, because the count is shared:

```sh
lg count $R1:$PORT 30 contoso-books
lg count $R2:$PORT 30 contoso-books
```

<!-- gate: output -->
```text
contoso-books: 200=20 429=10  (30 requests, slowest 8 ms)
# ...
contoso-books: 429=30  (30 requests, slowest 7 ms)
```

Redis holds the counters (lab step 12). The key has the route, the rule, the
tenant, and the epoch second of the start of the hour. The value counts
every request, limited ones too. It reads 80 for northwind-books, which
sent 80 requests. It reads 81 for acme-books, because the 80 requests of
lab step 10 were followed by one `lg head`, which was also counted. It reads
60 for contoso-books (30 requests to each replica), and 21 for
`warmup-global`, because the script's warm-up loop sends requests until the
first 429, and that is the 21st:

```sh
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done'
```

<!-- gate: output -->
```text
p13-07-app/gw/http_httproute/p13-07-app/shop/rule/0/match/0/*_httproute/p13-07-app/shop/rule/0/match/0/*_rule-0-match-0_acme-books_1797937200 = 81
p13-07-app/gw/http_httproute/p13-07-app/shop/rule/0/match/0/*_httproute/p13-07-app/shop/rule/0/match/0/*_rule-0-match-0_contoso-books_1797937200 = 60
p13-07-app/gw/http_httproute/p13-07-app/shop/rule/0/match/0/*_httproute/p13-07-app/shop/rule/0/match/0/*_rule-0-match-0_northwind-books_1797937200 = 80
p13-07-app/gw/http_httproute/p13-07-app/shop/rule/0/match/0/*_httproute/p13-07-app/shop/rule/0/match/0/*_rule-0-match-0_warmup-global_1797937200 = 21
```

The number at the end of each key, 1797937200, is divisible by 3600, so the
window is a fixed hour aligned to the clock, and the `retry-after` value
agrees with it. A tenant's budget therefore renews at the top of the hour,
not an hour after its first request. The ratelimit README describes
epoch-aligned windows for week and longer, not for the hour, so this is what
the recording showed, not a documented guarantee. The same alignment is why a
run that straddles the top of an hour can give wrong counts (see the last
part of this step).

The key contains the route, so the budget is per route. A policy that
targets a Gateway applies its rule to each route of that gateway, with
separate counters for each, so a tenant's total across N routes can reach N
times the limit. A request that matches several global rules counts against
each of them, and it is limited if any of them says so. Both points are in
Envoy Gateway's [rate limit types][eg-rl-types] and its
[global rate limit task][eg-global] (cited, not run: the lab has one route
and one rule). `shared: true` on a rule makes one bucket across the
policy's targets instead (types file, cited, not run).

The lab does not measure latency. The slowest request in each count was 7 to
11 ms, on an idle runner. That is not a benchmark of the extra hop.

#### Redis stopped: fail open, fail closed, and Redis back

These steps are deliberate failures (part C of the lab). Redis is scaled to
zero, and the gateway is at its default, which is fail open. Acme-books is
already over its limit:

```sh
kubectl -n p13-07-redis scale deploy/redis --replicas=0
kubectl -n p13-07-redis wait --for=delete pod -l app=redis --timeout=120s
lg count $GW:80 40 acme-books
```

<!-- gate: output -->
```text
deployment.apps/redis scaled
# ...
pod/redis-76895687cd-hqm5v condition met
# ...
acme-books: 200=40  (40 requests, slowest 104 ms)
```

The rate limit service logs the Redis failures (lab step 13):

```sh
kubectl -n envoy-gateway-system logs deploy/envoy-ratelimit --tail=30 | grep -v 'pool' | tail -3 | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<ip>/g' | cut -c1-220
```

<!-- gate: output -->
```text
time="2026-12-22T11:49:35Z" level=error msg="creating redis connection error : dial tcp <ip>:6379: connect: connection refused"
time="2026-12-22T11:49:35Z" level=warning msg="rate limit call failed with a Redis error: response returned from Conn: EOF (0 similar errors suppressed)"
time="2026-12-22T11:49:37Z" level=error msg="creating redis connection error : dial tcp <ip>:6379: connect: connection refused"
```

Every request passed, though the tenant was over its limit. The slowest of
the 40 took 104 ms, about the 100 ms timeout, so at least one request waited
for the timeout before it failed open. The lab recorded only the slowest
request, so it does not show that the others waited. That is fail open: the
limit is not enforced while Redis is down, and the edge keeps serving.

Next, `failClosed` is set to `true` in the controller config and the
controller restarts (lab step 14). Then the same tenant gets a 500 for every
request, with an empty body:

```sh
kubectl -n envoy-gateway-system get cm envoy-gateway-config -o yaml | sed 's/failClosed: false/failClosed: true/' | kubectl replace -f -
kubectl -n envoy-gateway-system rollout restart deploy/envoy-gateway
kubectl -n envoy-gateway-system rollout status deploy/envoy-gateway --timeout=180s
lg count $GW:80 40 acme-books
lg head $GW:80 acme-books
```

<!-- gate: output -->
```text
configmap/envoy-gateway-config replaced
# ...
deployment.apps/envoy-gateway restarted
# ...
deployment "envoy-gateway" successfully rolled out
# ...
acme-books: 500=40  (40 requests, slowest 106 ms)
# ...
HTTP 500
content-length: 0
```

The slowest 500 took 106 ms, about the timeout again, and as before only
the slowest was recorded.

Then Redis comes back (lab step 15). Its counters were in memory, so they
went with the Pod, and a scan should list nothing of any earlier tenant. It
lists one. The 30 `probe-back` keys are the lab's own requests, one tenant
each, sent to see Redis answer again. The `acme-books` key reads 6, though
the lab sent no acme-books request after Redis came back. It sent acme-books
requests only while Redis was down, so these 6 counts belong to those
requests, and they reached the new Redis after it came back. The lab did not
log which requests they were, so this is a reading of the script and not a
measurement, and it did not establish why the counts arrived late. The last
part of this step returns to it.

```sh
kubectl -n p13-07-redis scale deploy/redis --replicas=1
kubectl -n p13-07-redis rollout status deploy/redis --timeout=180s
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done' | sed 's#^.*_rule-0-match-0_##'
```

<!-- gate: output -->
```text
deployment.apps/redis scaled
# ...
deployment "redis" successfully rolled out
# ...
acme-books_1797937200 = 6
probe-back-0_1797937200 = 1
# ...
probe-back-9_1797937200 = 1
```

Then a new tenant and acme-books, which was seen before, are each sent 80
requests. The new tenant, fabrikam-books, gets the limit: 20 pass, 60 are
limited, and its key reads 80. Acme-books does not: 10 pass, 70 are limited,
and its key reads 90, which is 80 plus 10. Those 10 extra counts took 10 of
its 20 passes. The scan is long, and only the first lines of it are quoted:

```sh
lg count $GW:80 80 fabrikam-books
lg count $GW:80 80 acme-books
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done' | sed 's#^.*_rule-0-match-0_##'
```

<!-- gate: output -->
```text
fabrikam-books: 200=20 429=60  (80 requests, slowest 7 ms)
# ...
acme-books: 200=10 429=70  (80 requests, slowest 7 ms)
# ...
acme-books_1797937200 = 90
fabrikam-books_1797937200 = 80
```

The choice is between two costs. Fail open keeps the edge serving while
quotas are not enforced, which suits a noisy-neighbour limit. Fail closed
protects a downstream service or a contractual cap, but it turns a Redis
outage into a 500 for every tenant (the script's wait loop needed 20 such
500s from tenants it had not used, which the transcript does not print), so
use it only when Redis is highly available. In this lab the setting is one value for the controller, so every
limit shares it.

#### Cited, not run, and the limits of the recording

The recording did not run these. Each one is cited, or stated as a limit.

- **The Istio edge.** The EnvoyFilter, the Lua filter and the JWT-derived
  `x-tenant` were not run. The two Envoy filters this step ran are
  documented on the [local rate limit][ef-local] and [rate limit][ef-rl]
  filter pages. Istio's task, [Enabling Rate Limits using Envoy][istio-rl],
  sets a global limit at the ingress gateway and a local limit on a
  service's sidecar. It says the local limiter can be combined with the
  global one to reduce load on the global service. It was not run here. The
  Threats table says **Not run** for the same reason.
- **Redis with a password or TLS.** The lab's Redis has neither and relies on
  the NetworkPolicy. Envoy Gateway takes a `certificateRef` in
  `RedisTLSSettings`, in its [API types][eg-types]. That is a client
  certificate. The v1.10.1 `RateLimitRedisSettings` type has a `url`, a
  `urlRef` and `tls`, and no password field. The route for a password is the
  container environment: set `REDIS_AUTH` or `REDIS_AUTH_FILE` on the rate
  limit container through `rateLimitDeployment.container.env` or `patch`
  (types and [README][rl-readme], cited, not run). Prefer `REDIS_AUTH_FILE`
  from a mounted Secret, because the service re-reads it on every
  connection, so a rotated password keeps working.
- **One rate limit service Pod.** The lab ran a single one (`envoy-ratelimit
  1/1`). It is a failure point of its own, and its outage takes the same
  path as a Redis outage: the proxy fails open or, with `failClosed`, returns
  a 500. The API
  types have `rateLimitDeployment` for its replicas, `rateLimitHpa` for
  autoscaling and `rateLimitPDB` for a disruption budget. They were not run.
- **Counters per route, and several rules.** The lab has one route and one
  rule, so the per-route budget, `shared: true` and a request that matches
  several rules were not run. The paragraph after the Redis keys above says
  what the types document.
- **A highly available Redis.** The lab ran one Redis Pod. The types
  document a comma-separated `url` for Sentinel and Cluster, but Envoy
  Gateway v1.10.1 sets no `REDIS_TYPE` on the rate limit container (its
  `resource.go` sets only `REDIS_SOCKET_TYPE` and `REDIS_URL`). The
  [README][rl-readme] says that variable selects the deployment type, so
  find out how your version sets it (for example `rateLimitDeployment.container.env`
  or `patch`) before you rely on an HA Redis. The [global rate limit
  task][eg-global] does not cover it. No failover was run.
- **A rule with no `clientSelectors`, and a fallback for requests with no
  tenant.** The lab shows that a request with no `x-tenant` is not limited.
  A rule with no `clientSelectors` is not the fallback for those requests:
  per the [rate limit types][eg-rl-types], it applies to all traffic of the
  route, so it is a route-wide cap that counts every tenant's requests as
  well, next to the per-tenant rules (for local rules the strictest limit
  applies). A bucket only for requests without `x-tenant` needs a selector
  built another way, for example an inverted header match. The Istio edge's
  shared default bucket therefore has no direct equivalent in the lab's
  policy. None of this was run.
- **The hour boundary.** Redis windows are aligned to the clock hour, so a
  run that crossed the top of an hour would see its counters reset. The
  script waits for the next hour when fewer than 5 minutes of the current
  one are left. The recording did not need that wait, so the guard itself
  was not exercised.
- **The first seconds after Redis returns.** In this recording the first
  requests after Redis returned were not exact. Acme-books passed 10
  requests instead of 20, and its key read 90 for 80 requests. The 10 extra
  counts arrived from requests sent while Redis was down, though the script
  waited for 30 healthy requests first, and that did not prevent it. The
  recording before this one, of the same script, was exact for acme-books,
  and the 10 late counts landed on the `probe-closed` tenants of the wait
  loop instead, which are not in this recording. Some earlier development
  runs also had acme-books pass 10 requests instead of 20. The extra counts
  are not established by the lab. The [README][rl-readme] of the rate limit
  service documents a candidate, under "Request Deadlines": a Redis command
  already handed to Redis "is always executed, and counted towards the rate
  limit, even if its caller gives up". So a count can land after the caller
  was answered. The README names `REDIS_POOL_SIZE`, whose default is 10
  connections, and `REDIS_MAX_INFLIGHT`, which bounds such commands. The
  late counts add up to 10 in this recording and in the one before it,
  which fits a pool of 10. The lab did not tie that to the extra passes, so
  it stays a candidate. Do not tune alerts on the first minute of a
  recovery.
- **The GitHub API in lab step 1.** The script reads the install manifest's
  digest from the unauthenticated GitHub API, as the first step of
  [Part 02 ch.08](../02-networking/08-grpc-streaming-and-gateway-resilience.md)
  does. In one run the API answered 403 from a shared address, and the check
  failed closed before any lab step. A reader on a shared address can hit
  the same limit. Passing a token would avoid it, and that was not applied
  or run.
- **The Envoy proxy version.** The transcript does not record the proxy
  image. The lab does not override it, so the data plane ran Envoy Gateway
  v1.10.1's default, which the source pins as
  `docker.io/envoyproxy/envoy:distroless-v1.40.2@sha256:09ca6f21...`
  (`api/v1alpha1/shared_types.go`, cited, not observed). The
  [release matrix][eg-matrix] pairs v1.10 with `distroless-v1.40.x`.
- **Redis unreachable by dropped packets.** The lab stopped Redis by scaling
  it to zero, so the Service had no endpoints and connections were refused
  quickly. It did not run the harder failure, in which packets are dropped
  (a NetworkPolicy, for example) and not refused. A dropped path costs each
  request up to the proxy timeout, then fails open or closed, and the
  service-side `REDIS_TIMEOUT` and `REDIS_IO_TIMEOUT` apply (see the
  [README][rl-readme]). Only the refused case was run.

[ef-local]: https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/local_rate_limit_filter
[ef-rl]: https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/rate_limit_filter
[eg-types]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/envoygateway_types.go
[eg-rl-types]: https://github.com/envoyproxy/gateway/blob/v1.10.1/api/v1alpha1/ratelimit_types.go
[eg-global]: https://gateway.envoyproxy.io/docs/tasks/traffic/global-rate-limit/
[eg-matrix]: https://gateway.envoyproxy.io/news/releases/matrix/
[istio-rl]: https://istio.io/latest/docs/tasks/policy-enforcement/rate-limit/
[rl-readme]: https://github.com/envoyproxy/ratelimit/blob/a7a61514/README.md

## How it works under the hood

**Gateway API vs Ingress: the semantic differences.**

- **Roles.** Ingress collapsed everything into one resource; Gateway API
  splits **infra-team** concerns (the `Gateway` + listeners + TLS) from
  **app-team** concerns (the `HTTPRoute` + paths). A feature team can
  add an `HTTPRoute` referencing the platform's `Gateway` without
  needing rights to modify the gateway itself.
- **Typed routing.** Ingress had `kubernetes.io/ingress.class` +
  controller-specific annotations for header-based routing, weighted
  splits, retries, timeouts. Gateway API has typed fields for all of
  these (`spec.rules[].matches[].headers`, `spec.rules[].backendRefs[].weight`,
  `spec.rules[].timeouts`).
- **Cross-namespace routes.** A `Gateway` admits routes from the
  namespaces its `allowedRoutes` names. This chapter uses `Same`, so only
  routes in `bookstore-platform` attach. The other direction needs a
  `ReferenceGrant` in the target namespace: each backend namespace in
  `gateway.yaml` grants the named Services to the edge routes, and no more.

**Filter insertion.** An EnvoyFilter `INSERT_BEFORE` places a filter
relative to a named anchor. The WasmPlugin uses `phase: AUTHN`, which
places the WAF before Istio's authn filters, so it runs before the JWT
verifier from ch.13.04. The Lua filter sits before
`envoy.filters.http.jwt_authn`, so it strips the client's `x-tenant`
before the verifier can set it. The rate limit sits before
`envoy.filters.http.router`, the last stop.

**The WASM binary is OCI-distributed.** The WasmPlugin `url` names an OCI
image. Pin it by digest (`oci://...@sha256:<DIGEST>`), so a new push to a
tag cannot change the behaviour that was reviewed. The example pins the
digest of tag 0.5.0, and the tag stays in a comment.

**Token-bucket vs leaky-bucket.** Envoy's local rate limiter is a
**token bucket**: a bucket holds N tokens; each request consumes one;
the bucket refills `tokens_per_fill` every `fill_interval`. When the
bucket is empty, requests get 429 + `Retry-After`. The alternative,
**leaky bucket**, accumulates incoming requests and drains them at a
fixed rate. Production picks token-bucket for the edge because the
operator-visible cost ("X req / Y seconds / tenant") is familiar.

**The tenant key comes from the token, not from parsing it.**
`edge/jwt-policies.yaml`'s RequestAuthentication copies a verified token's
`tenant` claim to the `x-tenant` header (`outputClaimToHeaders`). A route
action reads that header
as the descriptor key. A request with no token has no `x-tenant` and uses
the default bucket. The Lua filter exists for one reason: a client can send
its own `x-tenant`, and only the verified token may set it.

**Filter performance.** Measure the WAF and the TLS handshake on your own
traffic before you set a latency budget. This chapter does not benchmark
them. Real-time paths with a tight budget may need a smaller rule set.

## Production notes

> **In production:** **Rate-limit "thundering herd" on reset.** The
> token bucket refills at the `fill_interval` boundary; if 10,000
> clients hit the limit at second 5 and the bucket resets at second
> 10, all 10,000 retry simultaneously at second 10. Jitter the
> `Retry-After` value on the client side (some clients respect it as
> "wait random(0, N)"). This chapter sends a fixed `10`, and it does
> not build a global limiter on the Istio edge that would smooth the
> curve. A fixed hourly window does not smooth it either (step 8).

> **In production:** **Redis behind the global limiter.** The Redis of
> step 8 has no password, no TLS and one replica. Production needs auth and
> TLS. Envoy Gateway's rate limit backend takes a TLS client certificate
> reference (`RedisTLSSettings.certificateRef`, cited, not run). Its Redis
> settings have no password field; the container environment does: set
> `REDIS_AUTH_FILE` (re-read on every connection, so it survives rotation)
> or `REDIS_AUTH` through `rateLimitDeployment.container.env` or `patch`
> (cited, not run). Keep the
> counters in an HA Redis, or accept a reset on failover: step 8 shows that
> a restart clears them.
> The fixed hourly window also means every tenant's budget renews at the
> same instant, the top of the hour, so plan for that spike.

> **In production:** **Failure mode, and a metric.** Decide what a Redis
> outage does to your limits. A noisy-neighbour limit can fail open. A
> contractual cap or a safety control may need to fail closed. In step 8,
> `failClosed` is one setting for the whole controller, so every limit shares
> it, and a gateway that can set it per limit would be worth choosing.
> The rate limit service is one Pod in the lab, and its outage takes the
> same path, so run more than one (`rateLimitDeployment`, `rateLimitHpa`,
> `rateLimitPDB`).
> Alert on the service's own metrics
> `ratelimit.service.call.should_rate_limit.redis_error` and `cmd_io_timeout`,
> and on `inflight` and `cmd_inflight` growing (its [README][rl-readme],
> "Redis failover and unresponsive Redis"). Those are the service's statsd
> names. Envoy Gateway v1.10.1 runs it with `USE_STATSD=false` and
> Prometheus on, through a statsd mapping, so search Prometheus for the
> mapped names: `redis_error` becomes
> `ratelimit_service_should_rate_limit_error{err_type="redis_error"}`, and
> the mapping file has no rule for `cmd_io_timeout`, `inflight` or
> `cmd_inflight`, so check how those surface (cited, not run; the lab never
> scraped the metrics). Alert also on the
> `failure_mode_allowed` counter of Envoy's rate_limit filter, which counts
> requests let through because the limiter failed. The service's own
> `REDIS_TIMEOUT` (default 10 s) is separate from the 100 ms the proxy
> waits for the service, and `REDIS_MAX_INFLIGHT` bounds the commands in
> flight (cited, not run). To size a new global limit, set
> `shadowMode: true` on the rule: it counts and emits metrics without
> enforcing, so you can compare the limit with real traffic first (types
> file, cited, not run).

> **In production:** **WAF blocked but the attacker was legitimate**:
> the highest-friction misconfiguration. A legitimate customer
> types a book title with a quote; CRS 942100 fires; the request gets
> 403; the customer's checkout breaks. Two defences: (a) the path-scoped
> exclusion in step 7; (b) a **trust list** for known-good clients (large
> customers' IP ranges, the platform team's own offices) that skips the
> WAF. This chapter does not build the trust list.

> **In production:** **Bot detection: punt to a vendor.** Self-hosted
> bot detection is a deep rabbit hole (IP reputation, browser
> fingerprinting, behavioural scoring, CAPTCHA challenges). Real
> platforms buy this from a vendor: Cloudflare Bot Management,
> Akamai Bot Manager, hCaptcha Enterprise. The integration is
> usually "the vendor sets a cookie; the WAF checks the cookie". This
> chapter builds none of it.

> **In production:** **The CDN's WAF and yours run in series.** If
> you have a CDN with a WAF (most do), it runs **before** your
> origin's WAF. The CDN catches the volumetric attacks (DDoS,
> obvious scrapers); your origin's WAF catches the targeted ones
> (SQL-injection on a specific endpoint). They should overlap on
> the OWASP CRS rules to give defence in depth; the CDN's CRS may
> be a different version than yours, and *that* is the value of
> running both.

> **In production:** **Audit the audit log.** Coraza's audit log
> (`SecAuditLog /tmp/coraza-audit.log` in the chapter's config) is
> the forensic record of every blocked request. Ship it to Loki
> (ch.13.09); set Grafana queries for "top blocked rules over 24h",
> "top blocked tenants", "blocked-but-then-the-IP-also-succeeded-on-
> a-different-rule" (a sign of a tuning false positive). The
> chapter cross-refs the dashboard.

## Quick Reference

```sh
# Gateway API CRDs
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml

# Edge CA, Gateway + Routes (cert-manager installed first, step 2)
kubectl apply -f examples/bookstore-platform/edge/edge-ca.yaml
kubectl apply -f examples/bookstore-platform/edge/gateway.yaml
kubectl apply -f examples/bookstore-platform/edge/jwt-policies.yaml
kubectl -n bookstore-platform get secret edge-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > edge-ca.crt

# WAF + rate limit
kubectl apply -f examples/bookstore-platform/edge/coraza-wasmplugin.yaml
kubectl apply -f examples/bookstore-platform/edge/rate-limit-envoy-filter.yaml

# Verify
kubectl get gateway,httproute -A
kubectl -n bookstore-platform get wasmplugin,envoyfilter

# Test (port-forward)
kubectl -n bookstore-platform port-forward svc/bookstore-platform-edge-istio 8443:443 >/dev/null 2>&1 &
curl -s --cacert edge-ca.crt "https://localhost:8443/api/v2/search?q=1%27%20OR%20%271%27%3D%271"   # 403 from WAF
```

Minimal fragments (the full files are in `edge/`):

```yaml
# Gateway fragment: the TLS listener and the namespace policy
spec:
  gatewayClassName: istio
  listeners:
    - name: https
      protocol: HTTPS
      port: 443
      tls:
        mode: Terminate
        certificateRefs:
          - kind: Secret
            name: <TLS-SECRET>
      allowedRoutes:
        namespaces:
          from: Same
```

```yaml
# HTTPRoute fragment: one path prefix to one Service
spec:
  parentRefs:
    - name: <GATEWAY-NAME>
      sectionName: https
  rules:
    - matches:
        - path: { type: PathPrefix, value: /api/v2 }
      backendRefs:
        - { name: <SVC>, port: 8080 }
```

```yaml
# Coraza WAF WasmPlugin (fragment; the full file is edge/coraza-wasmplugin.yaml)
spec:
  selector:
    matchLabels: { gateway.networking.k8s.io/gateway-name: <GATEWAY-NAME> }
  url: oci://ghcr.io/corazawaf/coraza-proxy-wasm@sha256:<DIGEST>
  phase: AUTHN
  pluginConfig:
    default_directives: default
    directives_map: { default: ["Include @owasp_crs/*.conf", "SecRuleEngine On"] }
```

Rate limiting on Envoy Gateway (step 8). These are fragments, so they have
no `kind:` line:

```yaml
# envoy-gateway-config, namespace envoy-gateway-system, key envoy-gateway.yaml
rateLimit:
  backend:
    type: Redis
    redis:
      url: redis.p13-07-redis.svc.cluster.local:6379
  failClosed: false   # true: a Redis outage returns 500 to every request
  timeout: 100ms      # the default is 20ms
```

```yaml
# BackendTrafficPolicy spec: one bucket per x-tenant value
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: HTTPRoute, name: shop}]
  rateLimit:
    local:            # or global: one count, through the rate limit service
      rules:
        - clientSelectors: [{headers: [{name: x-tenant, type: Distinct}]}]
          limit: {requests: 20, unit: Hour}
```

```sh
# Toggle the Redis failure mode, then restart the controller
kubectl -n envoy-gateway-system get cm envoy-gateway-config -o yaml | sed 's/failClosed: false/failClosed: true/' | kubectl replace -f -
kubectl -n envoy-gateway-system rollout restart deploy/envoy-gateway

# Scan the Redis keys (one count per route, rule, tenant and hour)
kubectl -n p13-07-redis exec deploy/redis -c redis -- sh -c 'redis-cli --scan | sort | while read key; do echo "$key = $(redis-cli get "$key")"; done'
```

WAF rule tuning checklist:

- [ ] Start in `DetectionOnly` mode.
- [ ] Watch audit log for 14 days; daily review.
- [ ] Build path-specific exclusion list for legitimate-but-noisy rules.
- [ ] Flip to `On` after FP rate is < 1 / 1000 requests.

Checklist (edge wired correctly when all six are yes):

- [ ] Gateway API CRDs installed; `kubectl get gateway,httproute` shows
      the platform's `Gateway` is `PROGRAMMED: True`.
- [ ] Coraza WASM loaded; SQL-injection curl returns 403.
- [ ] Rate-limit fires after 100 req / 10 s / tenant; 429 includes
      `Retry-After: 10`.
- [ ] JWT verify (ch.13.04) still works: a bad token gets 401, and no
      token on `/api/*` gets 403.
- [ ] WAF audit log is shipped to Loki (cross-ref 13.09).
- [ ] CRS exclusion list documented per noisy rule, scoped to a path.

## Test your understanding

> Try each before opening the answer drawer. The act of trying is the exercise; the answer is the check.

1. **Why is the WAF at the edge gateway and not in each app?**
    <details><summary>Show answer</summary>

    (1) **Single point of policy**: one CRS ruleset protects all services; otherwise every team reimplements input validation differently. (2) **No code change**: security can deploy a rule without an app release. (3) **Performance**: Envoy's WASM filter at the edge runs once per request; in-app middleware runs N times across services. (4) **Audit**: one WAF log to ship to Loki, not N. (5) **Defense-in-depth**: apps still validate inputs, but the WAF catches mass-exploit patterns (SQLi, XSS, command injection) before they reach the app. The trade is the false-positive risk: a WAF rule blocks a legitimate request from one customer, and now you're paging at 2am.

    </details>

2. **You enable OWASP CRS in "blocking" mode and the storefront's `/checkout` endpoint starts returning 403 for ~3% of customers. What's the staged-rollout discipline?**
    <details><summary>Show answer</summary>

    The CRS in blocking mode is rule-set-too-strict for most apps day-one. Discipline: (1) **Detection-only mode** for 1-2 weeks: CRS logs would-be-blocks but doesn't enforce; you collect false-positives. (2) **Per-path exclusions**: `/checkout` may legitimately POST JSON that triggers SQL keyword rules; add `SecRuleRemoveTargetById` for those exact rules on that path. (3) **Threshold tuning**: CRS uses an anomaly score; raise the threshold for low-criticality paths. (4) **Per-tenant overrides** when a tenant's specific API legitimately triggers a rule. (5) **Then enable blocking** with the false-positive rate as a metric: alert when the block rate in the audit log rises above its pre-deploy baseline. Never go straight to blocking mode in production.

    </details>

3. **Compare local rate limiting (per-Envoy) vs global rate limiting (shared service): when do you choose each?**
    <details><summary>Show answer</summary>

    **Local** (Envoy's `local_ratelimit`): each replica counts independently. If you have 10 storefront pods and a 100 req/s/tenant limit, each pod allows 100, total 1000. Simple, no coordination, no latency added. Good when (a) load is roughly balanced across pods, (b) you accept ~10x the limit at peak, (c) you don't have a shared store. **Global** (`global_ratelimit` + Redis or Envoy's RLS): all pods share a counter, hard 100 req/s/tenant total. Adds one network hop per request for the lookup, requires Redis, scales differently. Choose global for hard contractual limits ("tenant X gets exactly 1000 req/min"), local for noisy-neighbor protection where approximations are fine. The lab measured this multiplier as the replica count: two replicas let twice the limit through, not more, and one shared count let exactly the limit through. [Step 8](#8-local-against-global-rate-limiting-run-on-envoy-gateway) has the transcript.

    </details>

4. **A tenant complains "we're getting rate-limited but our traffic spike is legitimate." What's the conversation and what's the technical answer?**
    <details><summary>Show answer</summary>

    First, validate: pull OpenCost + observability for that tenant: is the spike actually 10x baseline? If yes, the limit was set too conservatively. If no, it might be a buggy retry loop on their side. Technical: (a) add a descriptor entry for that tenant with a higher `max_tokens`, as a reviewed change to the EnvoyFilter; (b) move them to a higher tier with a documented higher cap; (c) set `max_tokens` above `tokens_per_fill` so a legitimate spike spends stored tokens. The conversation matters: rate limits are a *product feature*, not a technical guardrail. Customers should know their limits, see usage dashboards, and have a path to increase them. Surprising customers with 429s is a churn risk.

    </details>

5. **Hands-on: send a SQL injection (`?id=1' OR '1'='1`) and a normal request through the gateway. Check the WAF audit log in Loki. What fields prove the block was correct?**
    <details><summary>What you should see</summary>

    The audit log entry shows `rule_id`, `severity`, `category` (e.g. `942100` SQL Injection), the `matched_data` (the offending substring), the `request_uri`, the `tenant` header. The 403 response includes a request ID that ties back to the log line. The normal request is logged at info level with `rule_id: 0` (no match). The fields together prove (a) which rule fired, (b) what input triggered it, (c) which tenant/request. This is what you give the customer when they complain about a false positive: "rule X fired on input Y because Z." Without rich audit logs, every WAF complaint becomes a black box.

    </details>

6. **The Redis behind your global limiter is down. What does a tenant
   already over its limit get, what changes the answer, and what is the
   cost of the other choice?**
    <details><summary>Show answer</summary>

    With `failClosed: false`, the default, the gateway lets the request
    through. A tenant over its limit gets a `200`: in lab step 13 of
    [step 8](#8-local-against-global-rate-limiting-run-on-envoy-gateway),
    acme-books got `200=40` while it was over its limit. What changes the
    answer is `failClosed: true`. Then every request gets a `500`. Lab step 14
    shows it for acme-books, which was over its limit. The script's wait loop
    also needed 20 consecutive `500`s from 20 tenants it had not used, which
    covers tenants far under their limit, but the transcript does not print
    that loop. The
    cost of the other choice: fail open does not enforce quotas during the
    outage, and fail closed makes a Redis outage an outage of the whole edge
    for every tenant. Choose by what the limit protects, and make Redis
    highly available if you choose closed.

    </details>

## Further reading

- **Coraza docs** <https://coraza.io/docs/>; the canonical OWASP
  CRS-compatible Go-native WAF.
- **OWASP Core Rule Set** <https://coreruleset.org/docs/>; the
  rule bundle Coraza ships.
- **Envoy local rate limiter docs**
  <https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/local_rate_limit_filter>;
  the token-bucket reference.
- **Kubernetes Gateway API** <https://gateway-api.sigs.k8s.io/>; the
  v1 specification this chapter applies.
- **Istio Gateway API support**
  <https://istio.io/latest/docs/tasks/traffic-management/ingress/gateway-api/>.
- **Istio WasmPlugin** <https://istio.io/latest/docs/reference/config/proxy_extensions/wasm-plugin/>;
  the phases and the `@sha256:` digest form.
- **Istio RequestAuthentication**
  <https://istio.io/latest/docs/reference/config/security/request_authentication/>;
  `outputClaimToHeaders`, which step 4's tenant header depends on.
- **cert-manager CA issuer** <https://cert-manager.io/docs/configuration/ca/>.
- **Ibryam & Huß, _Kubernetes Patterns_ 2e, *Stateless Service*
  (ch.5)**: the request-response shape WAF + rate-limit specialise.
- **Envoy Gateway global rate limit task**
  <https://gateway.envoyproxy.io/docs/tasks/traffic/global-rate-limit/>;
  the Redis backend and the `BackendTrafficPolicy` form step 8 uses.
- **Envoy Gateway local rate limit task**
  <https://gateway.envoyproxy.io/docs/tasks/traffic/local-rate-limit/>;
  "a single instance of Envoy proxy", which is why each replica counts
  for itself.
- **Envoy Gateway API reference**
  <https://gateway.envoyproxy.io/docs/api/extension_types/>; the
  `BackendTrafficPolicy` fields.
- **Envoy rate_limit HTTP filter**
  <https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/rate_limit_filter>;
  `failure_mode_deny` and the failure counters.
- **envoyproxy/ratelimit README**
  <https://github.com/envoyproxy/ratelimit/blob/main/README.md>; the rate
  limit service and its Redis behaviour, including "Request Deadlines" and
  "Redis failover and unresponsive Redis".
- **Istio, Enabling Rate Limits using Envoy**
  <https://istio.io/latest/docs/tasks/policy-enforcement/rate-limit/>; a
  global limit at the ingress gateway, a local limit on a sidecar (not
  run).
