#!/usr/bin/env bash
# Chapter 11.12: a failing ACME challenge against Pebble. Tier A (kind).
# Recorded as steps 5a to 5g, after Part 4 of 11-12.sh.
#
# What it shows: an HTTP-01 challenge that fails twice, read down the chain
# Certificate, CertificateRequest, Order, Challenge. First a default-deny
# NetworkPolicy keeps cert-manager's self check out (the Challenge stays
# pending). Then a policy that admits cert-manager and not the ACME server:
# the self check passes, Pebble cannot validate, and the Order goes invalid.
# The fix is the missing ingress rule and `cmctl renew`.
#
# What it creates: cert-manager (cluster-wide CRDs, webhooks, ClusterRoles),
# a ClusterIssuer, and namespaces p11-12-cert-manager and p11-12-acme, both
# restricted. It refuses to start when cert-manager is already there and
# removes what it installed.
#
# It runs only against a kind cluster you own or were given (the kubectl
# context must start with kind-). The only ACME server is Pebble inside the
# cluster; no public CA is contacted and nothing reaches a cloud. It reads
# `docker stats` for the footprint, so the Docker engine must be local.
# Needs kubectl, helm, docker, openssl, jq and curl.
#
# The scrub function replaces challenge tokens, IP addresses and the generated
# number suffixes of object names in what is printed.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "$*; stopping" >&2; exit 2; }
scrub() {
  sed -E -e 's#(acme-challenge/)[A-Za-z0-9_-]+#\1<token>#g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<ip>/g' \
    -e 's/shop-[0-9]+(-[0-9]+)+/shop-<n>/g' \
    -e 's#/(my-order|authZ|chalZ|my-account)/[A-Za-z0-9_-]+#/\1/<id>#g'
}

# The same pins as 11-12.sh.
CM_CHART_VERSION=v1.21.3
CM_CHART_DIGEST=sha256:e482675aec32862d323a9218293ff7de81192337998615e4378c56498473f240
CMCTL_VERSION=v2.6.2
PEBBLE=ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef   # pebble 2.10.3
NS_CM=p11-12-cert-manager
NS=p11-12-acme
PSA_V=v1.37

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
CLUSTER=${ctx#kind-}
if [ -n "$(kubectl get crd -o name 2>/dev/null | grep 'cert-manager\.io')" ] ||
   [ -n "$(kubectl get ns "$NS_CM" "$NS" --ignore-not-found -o name 2>/dev/null)" ]; then
  echo "refusing to run: this lab installs and removes cert-manager. Use a fresh kind cluster." >&2; exit 2
fi

work=$(mktemp -d) && cd "$work" || exit 1
mkdir -p bin dl charts
export PATH="$work/bin:$PATH"
export HELM_REPOSITORY_CONFIG="$work/helm-repositories.yaml" HELM_REPOSITORY_CACHE="$work/helm-cache"
export HELM_CONFIG_HOME="$work/helm-config" HELM_REGISTRY_CONFIG="$work/helm-registry.json"
export KUBECTL_PAGER=cat

cleanup() {
  echo '## cleanup: remove what this run installed'
  kubectl delete namespace "$NS" --ignore-not-found --timeout=120s 2>&1
  kubectl delete clusterissuer p11-12-pebble --ignore-not-found 2>&1
  helm uninstall cert-manager -n "$NS_CM" 2>&1 | head -1
  kubectl delete namespace "$NS_CM" --ignore-not-found --timeout=120s 2>&1
  for crd in $(kubectl get crd -o name 2>/dev/null | grep 'cert-manager\.io'); do kubectl delete "$crd" --ignore-not-found --wait=false >/dev/null 2>&1; done
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha_ok() { # sha256 file
  if command -v sha256sum >/dev/null 2>&1; then echo "$1  $2" | sha256sum -c - >/dev/null 2>&1; else echo "$1  $2" | shasum -a 256 -c - >/dev/null 2>&1; fi
}
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    CMCTL_ARCH=linux_amd64; CMCTL_SHA=8f7f92e28cfc506cd90a97976cb443f2e0f54136cbd4e7bbcf890b6b5ee53511 ;;
  Linux-aarch64|Linux-arm64)
    CMCTL_ARCH=linux_arm64; CMCTL_SHA=1d53c93fde916268e055e7ef29a30bc52023cd1564593982797f67b490e827a5 ;;
  Darwin-arm64)
    CMCTL_ARCH=darwin_arm64; CMCTL_SHA=bffccede78a27d8c5efc28aa8a71c5b9b243cd65753e1ea606c858b445a000a3 ;;
  *) echo "unsupported platform $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac


f=cmctl_$CMCTL_ARCH.tar.gz
curl -fsSL --retry 3 -o "dl/$f" "https://github.com/cert-manager/cmctl/releases/download/$CMCTL_VERSION/$f" || fail "cmctl download failed"
sha_ok "$CMCTL_SHA" "dl/$f" || { rm -f "dl/$f"; fail "cmctl did not match its published SHA-256"; }
tar -xzf "dl/$f" -C bin cmctl && chmod +x bin/cmctl || fail "cmctl did not unpack"

helm pull oci://quay.io/jetstack/charts/cert-manager --version "$CM_CHART_VERSION" -d charts > pull.log 2>&1
chart=charts/cert-manager-$CM_CHART_VERSION.tgz
grep -q "Digest: $CM_CHART_DIGEST" pull.log && [ -s "$chart" ] || { rm -f "$chart"; fail "the cert-manager chart did not match its pinned digest"; }

echo '## step 5a: cert-manager and Pebble, with default-deny in the namespace that asks for certificates'
{
  for n in "$NS_CM" "$NS"; do
    cat <<YAML
---
apiVersion: v1
kind: Namespace
metadata:
  name: $n
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: $PSA_V
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: $PSA_V
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: $PSA_V
YAML
  done
} > namespaces.yaml
run <<'CMD'
kubectl apply -f namespaces.yaml
CMD
cat > cm-values.yaml <<'YAML'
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
YAML
run <<'CMD'
helm install cert-manager "charts/cert-manager-$CM_CHART_VERSION.tgz" -n "$NS_CM" -f cm-values.yaml --wait --timeout 5m 2>&1 | grep -E '^(NAME|STATUS):'
CMD
run <<'CMD'
cmctl check api --wait=2m
CMD

# Default deny, then what Pebble needs: cert-manager calls it on 14000, it
# resolves names, and it fetches challenge tokens from solver Pods. Nothing
# admits traffic to the solver Pods yet.
cat > netpol.yaml <<'YAML'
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
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
CMD

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=pebble" -addext "subjectAltName=DNS:pebble.p11-12-acme.svc,DNS:pebble.p11-12-acme.svc.cluster.local" -keyout pebble.key -out pebble.crt 2>/dev/null
kubectl create secret tls pebble-tls -n "$NS" --cert=pebble.crt --key=pebble.key >/dev/null || fail "no Pebble TLS Secret"
cat > pebble.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: pebble
  namespace: p11-12-acme
automountServiceAccountToken: false
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: pebble-config
  namespace: p11-12-acme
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
  namespace: p11-12-acme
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
          image: $PEBBLE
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
  namespace: p11-12-acme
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
YAML
run <<'CMD'
kubectl apply -f pebble.yaml
kubectl rollout status deployment/pebble -n "$NS" --timeout=180s | tail -1
CMD
cat > acme-issuer.yaml <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: p11-12-pebble
spec:
  acme:
    server: https://pebble.p11-12-acme.svc:14000/dir
    caBundle: $(base64 < pebble.crt | tr -d '\n')
    privateKeySecretRef:
      name: p11-12-pebble-account
    solvers:
      - http01:
          ingress:
            serviceType: ClusterIP
YAML
run <<'CMD'
kubectl apply -f acme-issuer.yaml
kubectl wait --for=condition=Ready clusterissuer/p11-12-pebble --timeout=120s
CMD
run <<'CMD'
kubectl get clusterissuers,issuers -A -o json | jq -r '.items[] | .spec.acme.server // empty'
CMD
[ "$(kubectl get clusterissuers,issuers -A -o json | jq -r '.items[] | .spec.acme.server // empty')" = "https://pebble.p11-12-acme.svc:14000/dir" ] || fail "an ACME server other than Pebble is configured"

# The chain, from the object you asked for down to the one that did the work.
chain() {
  run <<'CMD'
kubectl get certificate shop -n "$NS" -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
CMD
  run <<'CMD'
kubectl get certificaterequest -n "$NS" -o json | jq -r '.items[].status.conditions[] | "\(.type)=\(.status) \(.reason): \(.message)"' | scrub
CMD
  run <<'CMD'
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state) reason=\(.status.reason // "-")"' | scrub
CMD
  run <<'CMD'
kubectl get challenge -n "$NS" -o json | jq -r '.items[].status | "state=\(.state) presented=\(.presented) processing=\(.processing)\nreason: \(.reason)"' | scrub
CMD
}
ch_field() { kubectl get challenge -n "$NS" -o jsonpath="{.items[0].status.$1}" 2>/dev/null; }

echo '## step 5b: deliberate: nothing may reach the solver, so the self check fails and the Challenge stays pending'
cat > shop.yaml <<'YAML'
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
YAML
run <<'CMD'
kubectl apply -f shop.yaml
CMD
for i in $(seq 1 90); do case "$(ch_field reason)" in *'self check'*) break ;; esac; sleep 2; done
sleep 30
chain

echo '## step 5c: deliberate: admit cert-manager only. The self check passes, Pebble cannot validate, the Order goes invalid'
cat > solver-netpol.yaml <<'YAML'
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
YAML
run <<'CMD'
kubectl apply -f solver-netpol.yaml
CMD
for i in $(seq 1 120); do
  [ "$(kubectl get certificate shop -n "$NS" -o jsonpath='{.status.failedIssuanceAttempts}')" = 1 ] && break; sleep 2
done
sleep 5
chain
run <<'CMD'
kubectl get events -n "$NS" --field-selector involvedObject.kind=Challenge -o json | jq -r '.items[] | "\(.type) \(.reason): \(.message)"' | scrub
CMD

echo '## step 5d: what the ACME server saw, and when cert-manager will try again'
run <<'CMD'
kubectl logs -n "$NS" deployment/pebble | grep -E 'Attempting to validate|set INVALID' | sed -E 's/^Pebble [0-9\/]+ [0-9:]+ //; s/(authz|order|challenge) [A-Za-z0-9_-]{16,}/\1 <id>/g' | scrub | sort | uniq -c
CMD
run <<'CMD'
kubectl get certificate shop -n "$NS" -o json | jq -c '.status | {failedIssuanceAttempts, lastFailureTime}'
CMD

echo '## step 5e: the fix: admit the ACME server too. The failed Order stays failed until a new one is made'
cat > solver-fix.yaml <<'YAML'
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
YAML
run <<'CMD'
kubectl patch networkpolicy acme-solver -n "$NS" --type=merge --patch-file solver-fix.yaml
CMD
run <<'CMD'
sleep 60
kubectl get certificate shop -n "$NS" --no-headers | awk '{print $1, $2}'
kubectl get order -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name) state=\(.status.state)"' | scrub
CMD
run <<'CMD'
cmctl renew shop -n "$NS"
kubectl wait --for=condition=Ready certificate/shop -n "$NS" --timeout=180s
CMD

echo '## step 5f: the chain after the fix, and the certificate'
chain
kubectl get secret shop-tls -n "$NS" -o jsonpath='{.data.tls\.crt}' | base64 -d > shop.pem
run <<'CMD'
openssl x509 -in shop.pem -noout -issuer -ext subjectAltName | sed -E 's/(Pebble Intermediate CA) [0-9a-f]+/\1 <id>/'
CMD
run <<'CMD'
kubectl get certificate shop -n "$NS" -o json | jq -c '.status | {revision, failedIssuanceAttempts, lastFailureTime}'
CMD
ready=$(kubectl get certificate shop -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')

echo '## step 5g: the footprint'
nodes=$(docker ps --filter "label=io.x-k8s.kind.cluster=$CLUSTER" --format '{{.Names}}')
export nodes
run <<'CMD'
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}}' $nodes
cat /proc/pressure/memory
CMD
[ "$ready" = True ] || { echo "the Certificate is not Ready at the end" >&2; exit 1; }
exit 0
